import QtQuick
import QtQuick.Controls as Controls
import QtCore
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "BarServiceBridge.js" as BarServiceBridge

// OmaXCtl control window. Account selector, filter form, selected count,
// Unfollow (a countdown with Cancel while a batch runs), compact inspectable
// rows, and a History tab of the backup taken before each batch.
//
// A real floating window (like WebcamTuner), so it can be dragged by its title
// bar and stays open while the operator works elsewhere.
//
// All data and actions come from `x_tool following ...` as JSON. Commands are
// argv arrays, never shell strings, so no value is ever interpolated into a shell.
Item {
  id: root
  readonly property string moduleName: "moo.omaxctl"
  property QtObject bar: null
  property var settings: ({})
  property var hostWidget: null
  property var widgetHosts: []
  property var bridgePublication: null
  readonly property bool opened: window.visible

  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  readonly property string toolboxBin: Quickshell.env("DIL_BIN_ROOT") || Quickshell.env("HOME") + "/dil/toolbox/bin"
  readonly property string xTool: toolboxBin + "/x_tool"
  readonly property string reviewer: "OmaXCtl:" + (Quickshell.env("USER") || "operator")

  readonly property color fg: Commons.Color.popups.text
  readonly property color accent: Commons.Color.accent
  readonly property color dim: Qt.darker(fg, 1.5)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // ---- State
  property var accounts: []
  property string accountId: setting("accountId", "")
  property string scanId: setting("scanId", "")
  property var view: null
  property var rows: []
  property var ownProfile: null
  property string tab: "accounts"
  property real windowValue: setting("windowValue", 6)
  property string windowUnit: setting("windowUnit", "months")
  property int minFollowers: setting("minFollowers", 0)
  property bool verified: setting("verified", true)
  property bool likely: setting("likely", false)
  property string listTab: "followeds"
  readonly property bool onlySelected: listTab === "queue"
  property string expandedId: ""
  property var run: null
  property var audit: null
  property double auditNow: Date.now()
  property var history: []
  property var backup: null
  property bool armed: false
  property string message: ""
  property bool failed: false
  property bool loading: false
  property bool viewPending: false

  readonly property var unitDays: ({ days: 1, weeks: 7, months: 30 })
  readonly property real inactiveDays: Math.round(windowValue * unitDays[windowUnit])
  readonly property var account: accounts.find(function(a) { return a.id === accountId }) || null
  readonly property bool evidenceEnabled: verified || likely
  readonly property string viewKey: JSON.stringify([accountId, scanId, inactiveDays, minFollowers, verified, likely])
  readonly property bool runActive: !!run && ["starting", "running", "cancelling"].indexOf(run.state) !== -1
  readonly property bool auditActive: !!audit && ["starting", "running", "cancelling"].indexOf(audit.state) !== -1
  readonly property bool auditLaunching: actionProc.running && actionProc.actionName === "audit-run"
  readonly property int auditRead: audit && Array.isArray(audit.api_seen) ? audit.api_seen.length : 0
  readonly property int auditEstimate: account && account.profile_counts ? account.profile_counts.following || 0 : 0
  readonly property bool auditRateLimited: auditActive && audit.phase === "api" && audit.rate_remaining !== null
    && audit.rate_remaining !== undefined && audit.rate_remaining <= 2
  readonly property int auditWaitSeconds: auditRateLimited && audit.rate_reset
    ? Math.max(0, Math.ceil(audit.rate_reset + 5 - auditNow / 1000)) : 0
  readonly property int auditProgressValue: audit && audit.phase === "profiles" ? audit.profiles_done || 0 : auditRead
  readonly property int auditProgressTotal: {
    if (auditLaunching || !audit) return 0
    if (audit.phase === "api") return auditEstimate >= auditRead ? auditEstimate : 0
    if (audit.phase === "profiles" && Number.isFinite(audit.profiles_remaining))
      return auditProgressValue + Math.max(0, audit.profiles_remaining)
    return 0
  }
  readonly property int selectedCount: view ? view.counts.selected : 0
  readonly property int activeQueueCount: Object.keys(activeQueueIds).length
  readonly property int queueTabCount: runActive && activeQueueCount > 0 ? activeQueueCount : selectedCount
  readonly property int unfollowedCount: {
    var count = 0
    for (var i = 0; i < rows.length; i++) if (rows[i] && rows[i].unfollowed_at) count++
    return count
  }
  // Estimated X follow capacity based on X's published 5,000 base / 1.10x ratio rule,
  // current follow list net of unfolloweds, and queued/picked unfollows.
  readonly property int ownFollowersCount: (ownProfile && Number.isFinite(ownProfile.followers))
    ? ownProfile.followers
    : (account && account.profile_counts && Number.isFinite(account.profile_counts.followers) ? account.profile_counts.followers : 0)
  readonly property int currentFollowingCount: rows.length > 0
    ? Math.max(0, rows.length - unfollowedCount)
    : (ownProfile && Number.isFinite(ownProfile.following_count) ? ownProfile.following_count
      : (account && account.profile_counts && Number.isFinite(account.profile_counts.following) ? account.profile_counts.following : 0))
  readonly property int estimatedFollowLimit: Math.max(5000, Math.floor(ownFollowersCount * 1.10))
  readonly property int potentialNewFollows: Math.max(0, estimatedFollowLimit - currentFollowingCount)
  readonly property int overFollowLimit: Math.max(0, currentFollowingCount - estimatedFollowLimit)
  readonly property int plannedUnfollowCount: pickedCount > 0 ? pickedUnfollowableRows.length : selectedCount
  readonly property int projectedFollowingCount: Math.max(0, currentFollowingCount - plannedUnfollowCount)
  readonly property int projectedNewFollows: Math.max(0, estimatedFollowLimit - projectedFollowingCount)
  readonly property int projectedOverLimit: Math.max(0, projectedFollowingCount - estimatedFollowLimit)
  property string sortKey: ""
  property bool sortDesc: false
  function toggleSort(key, defaultDesc) {
    if (sortKey === key) sortDesc = !sortDesc
    else { sortKey = key; sortDesc = !!defaultDesc }
  }
  function sortRows(listIn, key, desc) {
    if (!key || listIn.length <= 1) return listIn
    if (key === "index") return desc ? listIn.slice().reverse() : listIn
    const dir = desc ? -1 : 1
    return listIn.slice().sort(function(a, b) {
      let cmp = 0
      if (key === "selected") {
        cmp = (a.eligible ? 1 : 0) - (b.eligible ? 1 : 0)
      } else if (key === "followers" || key === "inactive") {
        const field = key === "followers" ? "followers" : "inactive_days"
        const av = a[field], bv = b[field]
        const aMissing = av === null || av === undefined || av === ""
        const bMissing = bv === null || bv === undefined || bv === ""
        if (aMissing && bMissing) cmp = 0
        else if (aMissing) return 1
        else if (bMissing) return -1
        else cmp = Number(av) - Number(bv)
      } else if (key === "flags") {
        const av = flags(a), bv = flags(b)
        if (!av && !bv) cmp = 0
        else if (!av) return 1
        else if (!bv) return -1
        else cmp = av.localeCompare(bv)
      } else {
        const field = key === "account" ? "handle" : "name"
        const av = String(a[field] || "").toLowerCase()
        const bv = String(b[field] || "").toLowerCase()
        if (!av && !bv) cmp = 0
        else if (!av) return 1
        else if (!bv) return -1
        else cmp = av.localeCompare(bv)
      }
      if (cmp !== 0) return cmp * dir
      return String(a.handle || "").toLowerCase().localeCompare(String(b.handle || "").toLowerCase())
    })
  }
  readonly property var shownRows: sortRows(
    listTab === "queue"
      ? (runActive && activeQueueCount > 0
          ? rows.filter(function(r) { return !!activeQueueIds[r.id] && !r.unfollowed_at })
          : rows.filter(function(r) { return r.eligible }))
      : listTab === "unfollowed" ? rows.filter(function(r) { return !!r.unfollowed_at })
      : rows,
    sortKey, sortDesc)

  // Handles and names come from X. Strip markup before they reach any
  // Omarchy-owned component whose text format this plugin cannot set.
  function plain(value) { return String(value === undefined || value === null ? "" : value).replace(/[<>&]/g, "") }
  function t(key) { return strings.t(key) }
  function accountLabel(entry) {
    const handle = entry.handle ? "@" + plain(entry.handle) : ""
    const name = plain(entry.name || entry.display_name)
    return name && handle ? name + " · " + handle : name || handle || t("account.unknown")
  }

  function auditProgressText() {
    if (auditLaunching) return t("status.auditStarting")
    if (!audit) return t("audit.none")
    const state = t("audit.state." + audit.state)
    const format = Commons.I18n.formatNumber
    if (audit.phase === "api") {
      const pages = audit.api_pages || 0
      const pageLabel = strings.tn("audit.pages", pages).arg(format(pages))
      const counts = auditActive && auditProgressTotal > 0
        ? t("audit.estimated").arg(format(auditRead)).arg(format(auditProgressTotal)).arg(pageLabel)
        : t("audit.read").arg(format(auditRead)).arg(pageLabel)
      if (audit.state === "running" && auditWaitSeconds > 0) {
        const minutes = Math.floor(auditWaitSeconds / 60)
        const seconds = String(auditWaitSeconds % 60).padStart(2, "0")
        return t("audit.wait").arg(minutes + ":" + seconds).arg(counts)
      }
      return t("audit.progress").arg(state).arg(counts)
    }
    const details = audit.phase === "profiles"
      ? auditProgressTotal > 0
        ? t("audit.profileProgress").arg(format(auditProgressValue)).arg(format(auditProgressTotal))
        : t("audit.profiles").arg(format(auditProgressValue))
      : t("audit.list")
    return t("audit.progress").arg(state).arg(details)
  }

  function persist(values) {
    var entry = { id: root.moduleName }
    for (var existing in root.settings) if (existing !== "id") entry[existing] = root.settings[existing]
    for (var key in values) entry[key] = values[key]
    root.settings = entry
    if (root.hostWidget && "settings" in root.hostWidget) root.hostWidget.settings = entry
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function")
      root.bar.shell.updateEntryInline(root.moduleName, entry)
  }

  function filterArgs(forView) {
    var args = ["--inactive-days", String(inactiveDays), "--min-followers", String(minFollowers)]
    if (likely) args.push("--likely-inactive")
    if (!verified && (likely || !forView)) args.push("--no-verified-inactive")
    return args
  }

  function run_(proc, args) {
    if (proc.running) return false
    proc.environment = { PATH: root.toolboxBin + ":" + Quickshell.env("PATH") }
    proc.command = ["env", root.xTool, "following"].concat(args)
    proc.running = true
    return true
  }

  function refreshAccounts() { run_(accountsProc, ["accounts"]) }
  function refreshView() {
    if (!accountId || !scanId) { loading = false; return }
    loading = true
    if (viewProc.running) { viewPending = true; return }
    viewPending = false
    viewProc.requestKey = viewKey
    run_(viewProc, ["accounts", "--scan-id", scanId, "--account-id", accountId].concat(filterArgs(true)))
  }
  function refreshStatus() {
    if (!accountId) return
    if (!statusProc.running) {
      statusProc.requestAccount = accountId
      run_(statusProc, ["prune-status", "--account-id", accountId, "--tail", "5"])
    }
    if (!auditProc.running) {
      auditProc.requestAccount = accountId
      run_(auditProc, ["audit-status", "--account-id", accountId])
    }
  }
  function refreshHistory() { if (accountId) run_(historyProc, ["backups", "--account-id", accountId]) }
  function refreshOwnProfile() {
    if (!account || !account.handle || ownProfileProc.running) return
    ownProfileProc.requestHandle = String(account.handle).toLowerCase()
    ownProfileProc.environment = { PATH: root.toolboxBin + ":" + Quickshell.env("PATH") }
    ownProfileProc.command = ["env", root.xTool, "following", "profile-preview", "--handle", account.handle]
    ownProfileProc.running = true
  }
  function showBackup(id) { run_(backupProc, ["backup-show", "--account-id", accountId, "--backup-id", id]) }

  function chooseAccount(id, preferredScan) {
    var found = accounts.find(function(a) { return a.id === id })
    if (!found) return
    const saved = (found.scans || []).find(function(scan) { return scan.scan_id === preferredScan })
    const nextScan = saved ? saved.scan_id : found.default_scan_id || ""
    if (accountId !== found.id || scanId !== nextScan) {
      accountId = found.id
      scanId = nextScan
      view = null; rows = []; run = null; audit = null; history = []; backup = null; ownProfile = null
      armed = false; message = ""; failed = false
      clearPicked()
      persist({ accountId: accountId, scanId: scanId })
    }
    refreshView(); refreshStatus(); refreshHistory(); refreshOwnProfile()
  }

  function filtersChanged() {
    armed = false
    persist({ windowValue: windowValue, windowUnit: windowUnit, minFollowers: minFollowers, verified: verified, likely: likely })
    viewDebounce.restart()
  }

  function runAction(args) {
    if (actionProc.running) return false
    actionProc.actionName = args[0]
    actionProc.requestAccount = accountId
    return run_(actionProc, args)
  }

  function unfollow() {
    if (actionProc.running || runActive || selectedCount === 0 || !evidenceEnabled) return
    if (!armed) { armed = true; return }
    armed = false
    message = t("status.starting"); failed = false
    runAction(["prune-run", "--scan-id", scanId, "--account-id", accountId]
      .concat(filterArgs())
      .concat(["--target-id", "new", "--reviewer", reviewer, "--max-actions", String(Math.min(selectedCount, 1000))]))
  }
  function cancelRun() { if (run) runAction(["prune-cancel", "--run-id", run.run_id]) }
  function startAudit() {
    if (!account || !scanId || loading || auditActive) return
    if (runAction(["audit-run", "--scan-id", scanId, "--account-id", accountId, "--account-handle", account.handle, "--target-id", "new"])) {
      message = t("status.auditStarting")
      failed = false
    }
  }
  function stopAudit() { if (auditActive) runAction(["audit-cancel", "--audit-id", audit.audit_id]) }
  function setKeep(row, keep) {
    runAction(["whitelist", "--account-id", accountId, keep ? "--add" : "--remove", row.id, "--reason", "OmaXCtl keep list"])
  }

  function ageText(days) {
    if (days === null || days === undefined) return "—"
    if (days >= 365) return strings.t("age.years").arg(Commons.I18n.formatNumber(days / 365, 1))
    if (days >= 60) return strings.t("age.months").arg(Commons.I18n.formatNumber(Math.floor(days / 30)))
    return strings.t("age.days").arg(Commons.I18n.formatNumber(Math.floor(days)))
  }
  function followersText(count) {
    if (!Number.isFinite(count)) return "—"
    const format = Commons.I18n.formatNumber
    if (count <= 1000) return format(count)
    const millions = count >= 999950
    const compact = Math.round(count * 10 / (millions ? 1000000 : 1000)) / 10
    return t(millions ? "followers.millions" : "followers.thousands").arg(format(compact, compact % 1 ? 1 : 0))
  }
  function flags(row) {
    var out = []
    if (row.follows_you) out.push("󰁔")      // mutual
    if (row.kept) out.push("󰌾")             // keep list
    if (row.protected) out.push("󰍁")        // protected
    if (row.unfollowed_at) out.push("󰀍")    // already unfollowed
    if (row.evidence === "likely") out.push("~")
    else if (row.activity_status !== "complete") out.push("?")
    return out.join(" ")
  }
  function selectionReason(row) {
    if (row.eligible) return ""
    const reasons = row.reasons.map(function(reason) {
      if (reason === "mutual_or_unknown" && row.follows_you === true) return t("reason.follows_you")
      if (reason === "protected_or_unknown" && row.protected === true) return t("reason.protected")
      const key = "reason." + reason
      const label = t(key)
      return label === key ? reason.replace(/_/g, " ") : label
    })
    if (!evidenceEnabled) reasons.unshift(t("reason.evidence_filters_off"))
    return reasons.length ? t("row.reasons").arg(reasons.join(" · ")) : ""
  }
  function dateText(iso) {
    if (!iso) return "—"
    return new Date(iso).toLocaleString(Qt.locale(Commons.I18n.formatLocale), Locale.ShortFormat)
  }

  // Window sizing & placement: remember size, screen position, and zoom scale.
  readonly property size openingSize: Qt.size(720, 640)
  readonly property size compactLayoutSize: Qt.size(860, 660)
  property int expandedWidth: setting("windowWidth", openingSize.width)
  property int expandedHeight: setting("windowHeight", openingSize.height)
  property var savedWindowX: typeof settings.windowX === "number" && isFinite(settings.windowX) ? Math.round(settings.windowX) : null
  property var savedWindowY: typeof settings.windowY === "number" && isFinite(settings.windowY) ? Math.round(settings.windowY) : null
  property bool geometryHydrated: false
  property bool restoringPlacement: false
  property bool collapsed: false
  readonly property int collapsedHeight: Math.ceil(titleBar.height)
  // Interface zoom, 50..150%, Ctrl+= / Ctrl+-; Ctrl+0 resets to default (100%).
  readonly property int defaultScalePercent: 100
  property int scalePercent: Math.max(50, Math.min(150, setting("scalePercent", defaultScalePercent)))
  readonly property real fit: scalePercent / 100
  function setScale(percent) {
    scalePercent = Math.max(50, Math.min(150, percent))
    persist({ scalePercent: scalePercent })
  }
  function hydrateGeometryFromSettings() {
    if (geometryHydrated || !settings || Object.keys(settings).length === 0) return
    geometryHydrated = true
    if (typeof settings.windowWidth === "number" && isFinite(settings.windowWidth) && settings.windowWidth > 0)
      expandedWidth = Math.round(settings.windowWidth)
    if (typeof settings.windowHeight === "number" && isFinite(settings.windowHeight) && settings.windowHeight > 0)
      expandedHeight = Math.round(settings.windowHeight)
    if (typeof settings.windowX === "number" && isFinite(settings.windowX))
      savedWindowX = Math.round(settings.windowX)
    if (typeof settings.windowY === "number" && isFinite(settings.windowY))
      savedWindowY = Math.round(settings.windowY)
    if (typeof settings.scalePercent === "number" && isFinite(settings.scalePercent))
      scalePercent = Math.max(50, Math.min(150, Math.round(settings.scalePercent)))
  }

  // Per-account actions (expanded row & right-click menu): Open profile, Keep, Unfollow now.
  property var menuRow: null
  property point menuAt: Qt.point(0, 0)
  property bool menuConfirm: false
  property string rowConfirmId: ""
  property string pendingUnfollowId: ""
  property bool oneOffUnfollow: false
  property var activeQueueIds: ({})
  // Multi-select state for ad-hoc group actions (Keep / Unkeep / Unfollow).
  property var pickedIds: ({})
  property int lastPickedIndex: -1
  property bool bulkConfirm: false
  readonly property var pickedRows: {
    var out = []
    for (var i = 0; i < rows.length; i++) if (pickedIds[rows[i].id]) out.push(rows[i])
    return out
  }
  readonly property int pickedCount: pickedRows.length
  readonly property var pickedUnfollowableRows: pickedRows.filter(function(r) { return unfollowBlockReason(r) === "" })
  readonly property bool pickedAnyMutual: pickedUnfollowableRows.some(function(r) { return r.follows_you === true })
  readonly property bool pickedAnyProtected: pickedUnfollowableRows.some(function(r) { return r.protected === true })
  readonly property bool pickedAnyNotKept: pickedRows.some(function(r) { return !r.kept })
  readonly property bool pickedAnyKept: pickedRows.some(function(r) { return !!r.kept })
  function togglePick(row, rowIndex, shiftHeld) {
    if (!row) return
    bulkConfirm = false
    var next = Object.assign({}, pickedIds)
    if (shiftHeld && lastPickedIndex >= 0 && lastPickedIndex < shownRows.length && rowIndex >= 0 && rowIndex < shownRows.length) {
      var start = Math.min(lastPickedIndex, rowIndex)
      var end = Math.max(lastPickedIndex, rowIndex)
      for (var i = start; i <= end; i++) {
        if (shownRows[i] && shownRows[i].id) next[shownRows[i].id] = true
      }
    } else {
      if (next[row.id]) delete next[row.id]
      else next[row.id] = true
    }
    pickedIds = next
    lastPickedIndex = rowIndex
  }
  function clearPicked() {
    pickedIds = ({})
    lastPickedIndex = -1
    bulkConfirm = false
  }
  function keepPicked(keep) {
    if (actionProc.running || pickedCount === 0) return
    var ids = pickedRows.filter(function(r) { return keep ? !r.kept : !!r.kept }).map(function(r) { return r.id })
    if (ids.length === 0) return
    clearPicked()
    runAction(["whitelist", "--account-id", accountId, keep ? "--add" : "--remove"].concat(ids).concat(["--reason", "OmaXCtl keep list"]))
  }
  function unfollowPicked() {
    var targets = pickedUnfollowableRows
    if (actionProc.running || !evidenceEnabled || targets.length === 0) return
    if (runActive) { failed = true; message = t("menu.busy"); return }
    var ids = targets.map(function(r) { return r.id })
    var includeMutuals = targets.some(function(r) { return r.follows_you === true })
    var includeProtected = targets.some(function(r) { return r.protected === true })
    clearPicked()
    pendingUnfollowId = ids.length === 1 ? ids[0] : ""
    var qmap = {}
    for (var i = 0; i < ids.length; i++) qmap[ids[i]] = true
    activeQueueIds = qmap
    oneOffUnfollow = true
    actionProc.isOneOff = true
    message = strings.t("status.unfollowGroup").arg(Commons.I18n.formatNumber(ids.length))
    failed = false
    var args = ["prune-run", "--scan-id", scanId, "--account-id", accountId, "--ids"].concat(ids).concat([
      "--max-actions", String(Math.min(ids.length, 1000)), "--target-id", "new", "--reviewer", reviewer
    ]).concat(filterArgs())
    if (includeMutuals) args.push("--include-mutuals")
    if (includeProtected) args.push("--include-protected")
    if (!runAction(args)) {
      pendingUnfollowId = ""
      oneOffUnfollow = false
      actionProc.isOneOff = false
    }
  }
  // Realtime hover profile preview card.
  property var previewPendingRow: null
  property point previewPendingAt: Qt.point(0, 0)
  property var previewRow: null
  property point previewAt: Qt.point(0, 0)
  property var previewCache: ({})
  property var previewData: null
  property bool previewLoading: false
  property bool previewCardHovered: false
  function schedulePreview(row, item, yOffset) {
    if (!row || root.menuRow) return
    previewHideTimer.stop()
    const pt = item.mapToItem(content, 0, yOffset)
    if (previewRow && previewRow.id === row.id) {
      previewAt = pt
      return
    }
    previewPendingRow = row
    previewPendingAt = pt
    previewHoverTimer.restart()
  }
  function cancelPendingPreview(row) {
    if (previewPendingRow && (!row || previewPendingRow.id === row.id)) {
      previewHoverTimer.stop()
      previewPendingRow = null
    }
    if (previewRow && (!row || previewRow.id === row.id)) previewHideTimer.restart()
  }
  function hidePreview() {
    previewHoverTimer.stop()
    previewHideTimer.stop()
    previewPendingRow = null
    previewRow = null
    previewData = null
    previewLoading = false
  }
  function showPreviewNow(row, pt) {
    if (!row || root.menuRow) return
    previewRow = row
    previewAt = pt
    const key = String(row.handle || "").toLowerCase()
    const cached = previewCache[key]
    if (cached) {
      previewData = cached
      previewLoading = false
      return
    }
    previewData = null
    previewLoading = true
    if (previewProc.running) previewProc.running = false
    previewProc.requestHandle = key
    previewProc.environment = { PATH: root.toolboxBin + ":" + Quickshell.env("PATH") }
    previewProc.command = ["env", root.xTool, "following", "profile-preview", "--handle", row.handle]
    previewProc.running = true
  }
  function joinedText(raw) {
    if (!raw) return ""
    const d = new Date(raw)
    if (isNaN(d.getTime())) return ""
    return Qt.formatDate(d, "MMM yyyy")
  }
  function unfollowBlockReason(row) {
    if (!row) return ""
    if (row.kept) return t("menu.blockKept")
    if (row.unfollowed_at) return t("menu.blockDone")
    return ""
  }
  function unfollowConfirmText(row) {
    if (!row) return ""
    var notes = []
    if (row.follows_you) notes.push(t("menu.blockMutual"))
    if (row.protected) notes.push(t("menu.blockProtected"))
    return notes.length > 0
      ? strings.t("menu.unfollowConfirmNote").arg(row.handle).arg(notes.join(", "))
      : strings.t("menu.unfollowConfirm").arg(row.handle)
  }
  function openMenu(row, item, x, y) {
    hidePreview()
    menuRow = row
    menuConfirm = false
    menuAt = item.mapToItem(content, x, y)
  }
  function unfollowNow(row) {
    menuRow = null
    rowConfirmId = ""
    if (actionProc.running || !evidenceEnabled) return
    if (runActive) { failed = true; message = t("menu.busy"); return }
    pendingUnfollowId = row.id
    var singleQ = {}
    singleQ[row.id] = true
    activeQueueIds = singleQ
    oneOffUnfollow = true
    actionProc.isOneOff = true
    message = strings.t("status.unfollowOne").arg(row.handle); failed = false
    var args = ["prune-run", "--scan-id", scanId, "--account-id", accountId, "--ids", row.id,
      "--max-actions", "1", "--target-id", "new", "--reviewer", reviewer].concat(filterArgs())
    if (row.follows_you) args.push("--include-mutuals")
    if (row.protected) args.push("--include-protected")
    if (!runAction(args)) {
      pendingUnfollowId = ""
      oneOffUnfollow = false
      actionProc.isOneOff = false
    }
  }
  function applyPruneResults(results) {
    if (!Array.isArray(results) || results.length === 0 || rows.length === 0) return false
    var confirmed = {}
    var anyConfirmed = false
    for (var i = 0; i < results.length; i++) {
      var item = results[i]
      if (item && item.status === "confirmed" && item.id) {
        confirmed[String(item.id)] = item.at || new Date().toISOString()
        anyConfirmed = true
      }
    }
    if (!anyConfirmed) return false
    var changed = false
    var removedEligible = 0
    var nextRows = rows.map(function(r) {
      var ts = confirmed[String(r.id)]
      if (!ts || r.unfollowed_at) return r
      changed = true
      if (r.eligible) removedEligible++
      var copy = Object.assign({}, r)
      copy.unfollowed_at = ts
      copy.eligible = false
      var nextReasons = Array.isArray(r.reasons) ? r.reasons.slice() : []
      if (nextReasons.indexOf("already_unfollowed") === -1) nextReasons.unshift("already_unfollowed")
      copy.reasons = nextReasons
      return copy
    })
    if (!changed) return false
    const savedY = list.contentY
    rows = nextRows
    if (removedEligible > 0 && view && view.counts) {
      var nextView = Object.assign({}, view)
      nextView.counts = Object.assign({}, view.counts)
      nextView.counts.selected = Math.max(0, (view.counts.selected || 0) - removedEligible)
      view = nextView
    }
    Qt.callLater(function() {
      list.contentY = Math.min(savedY, Math.max(0, list.contentHeight - list.height))
    })
    return true
  }

  function rememberSize() {
    if (collapsed || window.width <= 0 || window.height <= collapsedHeight) return
    expandedWidth = window.width
    expandedHeight = window.height
    persist({ windowWidth: expandedWidth, windowHeight: expandedHeight })
  }
  function captureGeometry() {
    if (!window.visible || restoringPlacement || geometryProc.running) return
    if ((Quickshell.env("QT_QPA_PLATFORM") || "").includes("offscreen")) return
    geometryProc.command = ["hyprctl", "clients", "-j"]
    geometryProc.running = true
  }

  function toggleCollapse() {
    if (!collapsed) { rememberSize(); captureGeometry() }
    else if (window.width > 0) expandedWidth = window.width
    menuRow = null
    collapsed = !collapsed
  }

  function fitWindow(place) {
    if (!window.visible) return
    const height = collapsed ? collapsedHeight : expandedHeight
    if ((Quickshell.env("QT_QPA_PLATFORM") || "").includes("offscreen")) {
      const nativeWindow = titleBar.Window.window
      nativeWindow.width = expandedWidth
      nativeWindow.height = height
      return
    }
    const hasPos = place && typeof savedWindowX === "number" && isFinite(savedWindowX)
      && typeof savedWindowY === "number" && isFinite(savedWindowY)
    const sx = hasPos ? Math.round(savedWindowX) : 0
    const sy = hasPos ? Math.round(savedWindowY) : 0
    Hyprland.dispatch('(function() local w=hl.get_window("title:^OmaXCtl$"); if not w then return hl.dsp.no_op() end; '
      + 'local function mon_bounds(mon) '
      + '  local mw,mh=mon.width/mon.scale,mon.height/mon.scale; '
      + '  if (mon.transform or 0)%2==1 then mw,mh=mh,mw end; '
      + '  local r=mon.reserved or {}; '
      + '  local ux=(mon.x or 0)+(r.left or 0); local uy=(mon.y or 0)+(r.top or 0); '
      + '  local uw=mw-(r.left or 0)-(r.right or 0); local uh=mh-(r.top or 0)-(r.bottom or 0); '
      + '  return mon.x or 0, mon.y or 0, mw, mh, ux, uy, uw, uh end; '
      + 'local m=w.monitor; local matched=false; '
      + (hasPos
        ? 'for _,cand in ipairs(hl.get_monitors()) do '
          + 'local mx,my,mw,mh=mon_bounds(cand); '
          + 'if ' + sx + '>=mx and ' + sx + '<mx+mw and ' + sy + '>=my and ' + sy + '<my+mh then m=cand; matched=true; break end '
          + 'end; '
        : '')
      + 'if not m then return hl.dsp.no_op() end; '
      + 'local _,_,_,_,ux,uy,uw,uh=mon_bounds(m); '
      + 'local tw=math.max(1,math.min(' + expandedWidth + ',math.floor(uw*0.92))); '
      + 'local th=math.max(1,math.min(' + height + ',math.floor(uh*0.92))); '
      + 'hl.dispatch(hl.dsp.window.float({action="on",window=w})); '
      + 'hl.dispatch(hl.dsp.window.resize({window=w,relative=false,x=tw,y=th})); '
      + (hasPos
        ? 'if matched then '
          + 'local tx=math.max(ux,math.min(' + sx + ',math.max(ux,ux+uw-tw))); '
          + 'local ty=math.max(uy,math.min(' + sy + ',math.max(uy,uy+uh-th))); '
          + 'return hl.dsp.window.move({window=w,relative=false,x=tx,y=ty}) '
          + 'else return hl.dsp.window.center({window=w}) end end)()'
        : (place ? 'return hl.dsp.window.center({window=w}) end)()' : 'return hl.dsp.no_op() end)()')))
  }

  function useHost(widget) {
    hostWidget = widget
    bar = widget ? widget.bar : null
    if (widget) {
      settings = widget.settings || ({})
      hydrateGeometryFromSettings()
    }
  }
  function attach(widget) {
    if (widgetHosts.indexOf(widget) === -1) widgetHosts = widgetHosts.concat([widget])
    if (!hostWidget || hostWidget === widget) useHost(widget)
  }
  function detach(widget) {
    widgetHosts = widgetHosts.filter(function(host) { return host && host !== widget })
    if (hostWidget === widget) useHost(widgetHosts[0] || null)
  }
  function openFor(widget) { useHost(widget); open() }
  function open() { collapsed = false; window.visible = true; refreshAccounts() }
  function close() { armed = false; menuRow = null; hidePreview(); if (window.visible) rememberSize(); window.visible = false }
  function toggle() { if (root.opened) root.close(); else root.open() }

  Component.onCompleted: bridgePublication = BarServiceBridge.publish(widgetControls)
  Component.onDestruction: BarServiceBridge.clear(bridgePublication)
  QtObject {
    id: widgetControls
    readonly property bool opened: root.opened
    readonly property bool runActive: root.runActive
    function attach(widget) { root.attach(widget) }
    function detach(widget) { root.detach(widget) }
    function openFor(widget) { root.openFor(widget) }
    function close() { root.close() }
  }
  IpcHandler {
    target: root.moduleName
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function status(): string {
      return JSON.stringify({opened: root.opened, mapped: window.backingWindowVisible,
                             collapsed: root.collapsed, height: window.height, width: window.width, tab: root.tab,
                             nativeIconReady: identityLoader.status === Loader.Ready,
                             accountHandle: root.account ? root.account.handle : "", rows: root.rows.length,
                             loading: root.loading, auditLaunching: root.auditLaunching,
                             auditState: root.audit ? root.audit.state : "", failed: root.failed,
                             auditRead: root.auditRead, auditPages: root.audit ? root.audit.api_pages || 0 : 0,
                             auditWaitSeconds: root.auditWaitSeconds,
                             message: root.message || (root.audit ? root.audit.last_error || "" : "")})
    }
  }

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // ---- Commands
  Process {
    id: accountsProc
    stdout: StdioCollector { id: accountsOut; waitForEnd: true }
    stderr: StdioCollector { id: accountsErr; waitForEnd: true }
    onExited: function(code) {
      try {
        if (code !== 0) throw new Error("accounts command failed")
        const entries = JSON.parse(accountsOut.text).accounts
        if (!Array.isArray(entries)) throw new Error("account list missing")
        root.accounts = entries
        const selected = root.account || root.accounts[0]
        if (selected) root.chooseAccount(selected.id, root.scanId)
        else { root.view = null; root.rows = []; root.run = null; root.audit = null; root.loading = false }
      } catch (error) {
        root.failed = true
        root.message = accountsErr.text.trim() || root.t("error.accounts")
      }
    }
  }
  Process {
    id: viewProc
    property string requestKey: ""
    stdout: StdioCollector { id: viewOut; waitForEnd: true }
    stderr: StdioCollector { id: viewErr; waitForEnd: true }
    onExited: function(code) {
      if (requestKey === root.viewKey) {
        root.loading = false
        try {
          if (code !== 0) throw new Error("view command failed")
          const data = JSON.parse(viewOut.text)
          if (!root.evidenceEnabled) {
            data.counts.selected = 0
            data.counts.selected_verified = 0
            data.counts.selected_likely = 0
            for (const row of data.rows) row.eligible = false
          }
          root.view = data
          root.rows = data.rows
          if (data.active_run) root.run = data.active_run
        } catch (error) {
          root.failed = true
          root.message = viewErr.text.trim() || root.t("error.view")
        }
      }
      if (root.viewPending) Qt.callLater(root.refreshView)
    }
  }
  Process {
    id: statusProc
    property string requestAccount: ""
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (statusProc.requestAccount !== root.accountId) return
        try {
          var was = root.runActive
          var payload = JSON.parse(text)
          root.run = payload.run
          var nextQueue = {}
          if (root.runActive && Array.isArray(payload.queue_ids)) {
            for (var qi = 0; qi < payload.queue_ids.length; qi++) nextQueue[String(payload.queue_ids[qi])] = true
          }
          root.activeQueueIds = nextQueue
          root.applyPruneResults(payload.results)
          if (was && !root.runActive) {
            var wasOneOff = root.oneOffUnfollow
            root.oneOffUnfollow = false
            root.pendingUnfollowId = ""
            root.activeQueueIds = ({})
            root.refreshHistory()
            if (!wasOneOff) root.refreshView()
          }
        } catch (e) {}
      }
    }
  }
  Process {
    id: auditProc
    property string requestAccount: ""
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (auditProc.requestAccount !== root.accountId) return
        try {
          const previous = root.audit
          const latest = JSON.parse(text).audit
          if (previous && (!latest || latest.updated_at < previous.updated_at)) return
          root.auditNow = Date.now()
          root.audit = latest
          if (previous && latest && (latest.api_pages !== previous.api_pages || latest.known_following !== previous.known_following
              || latest.profiles_done !== previous.profiles_done || latest.state === "completed" && previous.state !== "completed"))
            root.refreshView()
        } catch (error) {}
      }
    }
  }
  Process {
    id: historyProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: { try { root.history = JSON.parse(text).backups || [] } catch (e) {} }
    }
  }
  Process {
    id: backupProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: { try { root.backup = JSON.parse(text) } catch (e) {} }
    }
  }
  Process {
    id: actionProc
    property string actionName: ""
    property string requestAccount: ""
    property bool isOneOff: false
    stdout: StdioCollector { id: actionOut; waitForEnd: true }
    stderr: StdioCollector { id: actionErr; waitForEnd: true }
    onExited: function(code) {
      var oneOff = isOneOff
      isOneOff = false
      if (requestAccount !== root.accountId) return
      if (code === 0) {
        root.failed = false
        root.message = ""
        if (actionName === "audit-run" || actionName === "audit-cancel") {
          try {
            const result = JSON.parse(actionOut.text)
            root.audit = result.audit || result
          } catch (error) {
            root.failed = true
            root.message = root.t("error.auditStatus")
          }
        }
      } else {
        if (oneOff) { root.pendingUnfollowId = ""; root.oneOffUnfollow = false }
        root.failed = true
        root.message = actionErr.text.replace(/^ERR \| x_tool following \| /, "").trim() || root.t("error.action")
      }
      root.refreshStatus()
      if (code === 0 && actionName !== "audit-run" && actionName !== "audit-cancel") {
        if (!oneOff) root.refreshView()
        root.refreshHistory()
      }
    }
  }

  Process {
    id: ownProfileProc
    property string requestHandle: ""
    stdout: StdioCollector { id: ownProfileOut; waitForEnd: true }
    onExited: function(code) {
      if (code !== 0 || !root.account || String(root.account.handle || "").toLowerCase() !== requestHandle) return
      try {
        const parsed = JSON.parse(ownProfileOut.text)
        if (parsed && parsed.ok) root.ownProfile = parsed
      } catch (e) {}
    }
  }
  Process {
    id: previewProc
    property string requestHandle: ""
    stdout: StdioCollector { id: previewOut; waitForEnd: true }
    onExited: function(code) {
      const handleKey = requestHandle
      if (!root.previewRow || String(root.previewRow.handle || "").toLowerCase() !== handleKey) return
      root.previewLoading = false
      if (code !== 0) return
      try {
        const parsed = JSON.parse(previewOut.text)
        if (parsed && parsed.ok) {
          var nextCache = Object.assign({}, root.previewCache)
          nextCache[handleKey] = parsed
          root.previewCache = nextCache
          root.previewData = parsed
        }
      } catch (e) {}
    }
  }
  Timer {
    id: previewHoverTimer
    interval: 350
    onTriggered: {
      if (root.previewPendingRow) root.showPreviewNow(root.previewPendingRow, root.previewPendingAt)
    }
  }
  Timer {
    id: previewHideTimer
    interval: 220
    onTriggered: {
      if (!root.previewCardHovered) root.hidePreview()
    }
  }
  Process {
    id: geometryProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try {
          var clients = JSON.parse(text)
          if (!Array.isArray(clients)) return
          var win = clients.find(function(c) { return c && c.title === "OmaXCtl" })
          if (!win || !Array.isArray(win.at) || !Array.isArray(win.size)) return
          var gx = Math.round(Number(win.at[0]))
          var gy = Math.round(Number(win.at[1]))
          var gw = Math.round(Number(win.size[0]))
          var gh = Math.round(Number(win.size[1]))
          if (!isFinite(gx) || !isFinite(gy) || gw <= 0 || gh <= 0) return
          var updates = {}
          var dirty = false
          if (root.savedWindowX !== gx) { root.savedWindowX = gx; updates.windowX = gx; dirty = true }
          if (root.savedWindowY !== gy) { root.savedWindowY = gy; updates.windowY = gy; dirty = true }
          if (!root.collapsed && gh > root.collapsedHeight) {
            if (root.expandedWidth !== gw) { root.expandedWidth = gw; updates.windowWidth = gw; dirty = true }
            if (root.expandedHeight !== gh) { root.expandedHeight = gh; updates.windowHeight = gh; dirty = true }
          }
          if (dirty) root.persist(updates)
        } catch (e) {}
      }
    }
  }
  Timer {
    interval: 1000
    repeat: true
    running: window.visible && !root.restoringPlacement
    onTriggered: root.captureGeometry()
  }
  Timer {
    id: placementSettle
    interval: 350
    onTriggered: root.restoringPlacement = false
  }
  Timer { id: viewDebounce; interval: 350; onTriggered: root.refreshView() }
  Timer {
    interval: 1000
    repeat: true
    running: root.opened && root.auditWaitSeconds > 0
    onTriggered: root.auditNow = Date.now()
  }
  // Polls only while the panel is open: fast while a batch counts down,
  // slower while the audit is still filling in the list.
  Timer {
    interval: root.auditActive ? 2000 : root.runActive ? 3000 : 20000
    repeat: true
    running: root.opened && !!root.accountId
    onTriggered: root.refreshStatus()
  }

  // ---- View
  // A compact switch with its label beside it, one line tall.
  component CheckRow: Row {
    id: check
    property string label: ""
    property string help: ""
    property bool checked: false
    property bool locked: false
    signal toggled()
    spacing: Style.space(6)
    opacity: locked ? 0.7 : 1
    ToggleSwitch {
      anchors.verticalCenter: parent.verticalCenter
      checked: check.checked
      interactive: !check.locked
      cursorRing: false
      foreground: root.fg
      accent: root.accent
      onToggled: check.toggled()
    }
    Text {
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      color: root.fg
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
      text: check.label
      MouseArea {
        anchors.fill: parent
        enabled: !check.locked
        hoverEnabled: true
        onClicked: check.toggled()
        PanelToolTip { visible: parent.containsMouse && check.help !== ""; text: check.help }
      }
    }
  }

  // A wide, always-visible scroll handle that is easy to grab and drag (scrub).
  component BigScrollBar: Controls.ScrollBar {
    id: bar
    policy: Controls.ScrollBar.AlwaysOn
    minimumSize: 0.06
    implicitWidth: Style.space(16)
    padding: Style.space(2)
    contentItem: Rectangle {
      implicitWidth: Style.space(12)
      radius: width / 2
      color: bar.pressed ? root.accent
        : bar.hovered ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.75)
        : Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.45)
    }
    background: Rectangle {
      radius: width / 2
      color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.08)
    }
  }

  // Jump to the first or last row of a list.
  component JumpButtons: Row {
    property var target: null
    spacing: Style.space(2)
    PanelActionButton {
      iconText: "󰘣"
      foreground: root.fg
      tooltipText: root.t("rows.top")
      onClicked: if (parent.target) parent.target.positionViewAtBeginning()
    }
    PanelActionButton {
      iconText: "󰘡"
      foreground: root.fg
      tooltipText: root.t("rows.bottom")
      onClicked: if (parent.target) parent.target.positionViewAtEnd()
    }
  }

  component MenuItem: MouseArea {
    id: item
    property string text: ""
    property bool danger: false
    signal activated()
    width: parent ? parent.width : 0
    height: Style.space(30)
    hoverEnabled: true
    onClicked: if (enabled) activated()
    Rectangle {
      anchors.fill: parent
      radius: Style.cornerRadius
      color: item.containsMouse && item.enabled ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.22) : "transparent"
    }
    Text {
      anchors { left: parent.left; leftMargin: Style.space(8); verticalCenter: parent.verticalCenter }
      textFormat: Text.PlainText
      text: item.text
      color: !item.enabled ? root.dim : item.danger ? root.accent : root.fg
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
      font.bold: item.danger
    }
  }

  component Label: Text {
    textFormat: Text.PlainText
    color: root.fg
    font.family: root.fontFamily
    font.pixelSize: Style.font.body
    elide: Text.ElideRight
  }

  FloatingWindow {
    id: window
    visible: false
    title: "OmaXCtl"
    implicitWidth: root.expandedWidth
    implicitHeight: root.collapsed ? root.collapsedHeight : root.expandedHeight
    minimumSize: Qt.size(0, root.collapsed ? root.collapsedHeight : 0)
    maximumSize: Qt.size(16777215, root.collapsed ? root.collapsedHeight : 16777215)
    color: Commons.Color.popups.background

    onVisibleChanged: {
      if (visible) {
        root.restoringPlacement = true
        floatWindow.restart()
        placementSettle.restart()
      }
    }
    onClosed: root.close()

    FileView {
      id: titlebarIdentity
      path: StandardPaths.writableLocation(StandardPaths.GenericCacheLocation) + "/omaxctl/titlebar/TitlebarIdentity.qml"
      blockLoading: true
      printErrors: false
      watchChanges: true
      onFileChanged: reload()
    }
    Loader {
      id: identityLoader
      source: titlebarIdentity.text() ? titlebarIdentity.path : ""
      // Wayland recreates the surface on a close and reopen.
      onLoaded: item.targetWindow = Qt.binding(function() { return window.visible ? titleBar.Window.window : null })
    }

    Shortcut { sequences: ["Ctrl++", "Ctrl+=", "Ctrl+Shift+="]; context: Qt.WindowShortcut; enabled: window.visible; onActivated: root.setScale(root.scalePercent + 10) }
    Shortcut { sequences: ["Ctrl+-", "Ctrl+_"]; context: Qt.WindowShortcut; enabled: window.visible; onActivated: root.setScale(root.scalePercent - 10) }
    Shortcut { sequences: ["Ctrl+0", "Ctrl+)"]; context: Qt.WindowShortcut; enabled: window.visible; onActivated: root.setScale(root.defaultScalePercent) }

    // A FloatingWindow's size preference does not resize an existing native
    // window, so once Hyprland has placed it: float it, cap it at 92% of the
    // usable area of its own monitor (scale, rotation and bars accounted for),
    // and center it.
    Timer {
      id: floatWindow
      interval: 100
      onTriggered: root.fitWindow(true)
    }
    Timer {
      id: resizeTitleBar
      interval: 50
      onTriggered: root.fitWindow(false)
    }
    Connections {
      target: root
      function onCollapsedChanged() { if (window.visible) resizeTitleBar.restart() }
      function onCollapsedHeightChanged() { if (root.collapsed && window.visible) resizeTitleBar.restart() }
    }

    // Title bar: drag anywhere on it to move the window; × closes.
    Rectangle {
      id: titleBar
      anchors { top: parent.top; left: parent.left; right: parent.right }
      height: Style.space(42)
      color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.06)

      MouseArea {
        objectName: "windowDragHandle"
        anchors.fill: parent
        cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor
        onPressed: window.startSystemMove()
        onDoubleClicked: root.toggleCollapse()
      }
      Row {
        anchors { left: parent.left; leftMargin: Style.space(12); verticalCenter: parent.verticalCenter }
        spacing: Style.space(8)
        Item {
          objectName: "toolbarGrip"
          width: 9
          height: 15
          anchors.verticalCenter: parent.verticalCenter
          Repeater {
            model: 6
            Rectangle {
              required property int index
              x: (index % 2) * 6
              y: Math.floor(index / 2) * 6
              width: 3
              height: 3
              radius: 1.5
              color: root.dim
            }
          }
        }
        OmaXCtlIcon {
          objectName: "windowPluginIcon"
          anchors.verticalCenter: parent.verticalCenter
          width: Style.font.icon
          height: Style.font.icon
          ink: root.fg
        }
        Label { anchors.verticalCenter: parent.verticalCenter; text: window.title; font.bold: true }
      }
      Row {
        anchors { right: parent.right; rightMargin: Style.space(6); verticalCenter: parent.verticalCenter }
        spacing: Style.space(4)
        PanelActionButton {
          objectName: "windowMinimizeButton"
          iconText: root.collapsed ? "⌄" : "−"
          foreground: root.fg
          tooltipText: root.t(root.collapsed ? "window.expand" : "window.collapse")
          focusable: true
          Accessible.name: tooltipText
          onClicked: root.toggleCollapse()
        }
        PanelActionButton {
          objectName: "windowCloseButton"
          iconText: "󰅖"
          foreground: root.fg
          tooltipText: root.t("window.close")
          onClicked: root.close()
        }
      }
    }

    // Content is laid out at no less than the compact size and scaled to fit.
    Item {
      id: content
      visible: !root.collapsed
      x: Style.space(14) * root.fit
      y: titleBar.height + Style.space(14) * root.fit
      width: window.width / root.fit - Style.space(28)
      height: Math.max(0, (window.height - titleBar.height) / root.fit - Style.space(28))
      transform: Scale { xScale: root.fit; yScale: root.fit }
      focus: true
      Keys.onEscapePressed: { if (root.menuRow) root.menuRow = null; else if (root.previewRow) root.hidePreview(); else if (root.bulkConfirm) root.bulkConfirm = false; else if (root.pickedCount > 0) root.clearPicked(); else if (root.rowConfirmId) root.rowConfirmId = ""; else root.close() }
      Keys.onPressed: function(event) {
        if ((event.modifiers & Qt.ControlModifier) !== 0) {
          if (event.key === Qt.Key_Plus || event.key === Qt.Key_Equal) {
            root.setScale(root.scalePercent + 10)
            event.accepted = true
            return
          }
          if (event.key === Qt.Key_Minus || event.key === Qt.Key_Underscore) {
            root.setScale(root.scalePercent - 10)
            event.accepted = true
            return
          }
          if (event.key === Qt.Key_0 || event.key === Qt.Key_ParenRight) {
            root.setScale(root.defaultScalePercent)
            event.accepted = true
            return
          }
        }
        var target = root.tab === "history" ? backupRows : list
        if (event.key === Qt.Key_Home) target.positionViewAtBeginning()
        else if (event.key === Qt.Key_End) target.positionViewAtEnd()
        else if (event.key === Qt.Key_PageDown) target.contentY = Math.min(target.contentHeight - target.height, target.contentY + target.height * 0.9)
        else if (event.key === Qt.Key_PageUp) target.contentY = Math.max(0, target.contentY - target.height * 0.9)
        else return
        event.accepted = true
      }

      // Realtime hover profile preview card.
      Rectangle {
        id: profilePreviewCard
        objectName: "profilePreviewCard"
        z: 48
        visible: !!root.previewRow && !root.menuRow && root.tab === "accounts"
        width: Style.space(340)
        height: previewColumn.implicitHeight + Style.space(20)
        x: Math.max(Style.space(8), Math.min(Style.space(260), content.width - width - Style.space(8)))
        y: Math.max(Style.space(8), Math.min(root.previewAt.y + Style.space(24), content.height - height - Style.space(8)))
        color: Commons.Color.popups.background
        border.color: Commons.Color.popups.border
        border.width: 1
        radius: Style.cornerRadius

        HoverHandler {
          onHoveredChanged: {
            root.previewCardHovered = hovered
            if (hovered) previewHideTimer.stop()
            else previewHideTimer.restart()
          }
        }

        Column {
          id: previewColumn
          anchors { left: parent.left; right: parent.right; top: parent.top; margins: Style.space(10) }
          spacing: Style.space(8)

          Row {
            width: parent.width
            spacing: Style.space(10)

            Rectangle {
              width: Style.space(44)
              height: Style.space(44)
              radius: width / 2
              color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.2)
              border.color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.18)
              border.width: 1
              clip: true
              Label {
                anchors.centerIn: parent
                font.bold: true
                color: root.accent
                text: root.previewRow ? String(root.previewRow.name || root.previewRow.handle || "?").slice(0, 1).toUpperCase() : ""
              }
              Image {
                anchors.fill: parent
                asynchronous: true
                fillMode: Image.PreserveAspectCrop
                sourceSize.width: 88
                sourceSize.height: 88
                source: root.previewData && root.previewData.avatar ? root.previewData.avatar : ""
                visible: status === Image.Ready
              }
            }

            Column {
              width: parent.width - Style.space(54)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)
              Row {
                width: parent.width
                spacing: Style.space(6)
                Label {
                  width: Math.min(implicitWidth, parent.width - (verifiedBadge.visible ? verifiedBadge.implicitWidth + Style.space(6) : 0))
                  font.bold: true
                  text: (root.previewData && root.previewData.name) || (root.previewRow ? root.previewRow.name || "@" + root.previewRow.handle : "")
                }
                Rectangle {
                  id: verifiedBadge
                  readonly property string vtype: root.previewData && root.previewData.verified_type ? root.previewData.verified_type : ""
                  readonly property bool isGold: vtype === "Business"
                  readonly property bool isGov: vtype === "Government"
                  readonly property bool isBlue: !isGold && !isGov && !!(root.previewData && root.previewData.blue_verified)
                  visible: isGold || isGov || isBlue
                  anchors.verticalCenter: parent.verticalCenter
                  implicitWidth: verifiedLabel.implicitWidth + Style.space(8)
                  implicitHeight: verifiedLabel.implicitHeight + Style.space(2)
                  radius: height / 2
                  color: isGold ? "#e8b923" : (isGov ? "#8b949e" : "#1d9bf0")
                  Label {
                    id: verifiedLabel
                    anchors.centerIn: parent
                    font.pixelSize: Math.max(9, Style.font.caption - 1)
                    font.bold: true
                    color: verifiedBadge.isGold ? "#14161a" : "#ffffff"
                    text: verifiedBadge.isGold ? "✓ Gold" : (verifiedBadge.isGov ? "✓ Gov" : "✓ Blue")
                  }
                }
              }
              Label {
                width: parent.width
                color: root.dim
                font.pixelSize: Style.font.caption
                text: root.previewRow ? "@" + ((root.previewData && root.previewData.handle) || root.previewRow.handle) : ""
              }
              Flow {
                width: parent.width
                spacing: Style.space(6)
                visible: !!root.previewRow
                Label {
                  visible: (root.previewData ? root.previewData.follows_you : (root.previewRow && root.previewRow.follows_you)) === true
                  color: root.accent
                  font.pixelSize: Style.font.caption
                  text: "󰁔 " + root.t("preview.followsYou")
                }
                Label {
                  visible: !!(root.previewRow && root.previewRow.kept)
                  color: root.dim
                  font.pixelSize: Style.font.caption
                  text: "󰌾 " + root.t("row.keep")
                }
                Label {
                  visible: (root.previewData ? root.previewData.protected : (root.previewRow && root.previewRow.protected)) === true
                  color: root.dim
                  font.pixelSize: Style.font.caption
                  text: "󰍁 " + root.t("menu.blockProtected")
                }
                Label {
                  visible: !!(root.previewRow && root.previewRow.unfollowed_at)
                  color: root.dim
                  font.pixelSize: Style.font.caption
                  text: "✕ " + root.t("result.confirmed")
                }
              }
            }
          }

          Label {
            width: parent.width
            visible: !!(root.previewData && root.previewData.bio)
            wrapMode: Text.Wrap
            elide: Text.ElideNone
            maximumLineCount: 5
            font.pixelSize: Style.font.caption
            text: root.previewData && root.previewData.bio ? root.previewData.bio : ""
          }

          Label {
            width: parent.width
            visible: text.length > 0
            color: root.dim
            font.pixelSize: Style.font.caption
            wrapMode: Text.Wrap
            text: {
              var parts = []
              var loc = root.previewData ? (root.previewData.location || "") : ""
              var based = root.previewData ? (root.previewData.account_based_in || "") : ""
              if (loc) parts.push("󰍎 " + loc)
              if (based && based.toLowerCase() !== loc.toLowerCase()) parts.push(based)
              if (root.previewData && root.previewData.website) parts.push(root.previewData.website)
              var joined = root.previewData ? root.joinedText(root.previewData.created_at) : ""
              if (joined) parts.push(strings.t("preview.joined").arg(joined))
              return parts.join(" · ")
            }
          }

          Label {
            width: parent.width
            color: root.dim
            font.pixelSize: Style.font.caption
            wrapMode: Text.Wrap
            text: {
              if (!root.previewRow) return ""
              var parts = []
              var followers = root.previewData && Number.isFinite(root.previewData.followers) ? root.previewData.followers : root.previewRow.followers
              parts.push(strings.t("preview.followers").arg(root.followersText(followers)))
              if (root.previewData && Number.isFinite(root.previewData.following_count))
                parts.push(strings.t("preview.following").arg(root.followersText(root.previewData.following_count)))
              if (root.previewData && Number.isFinite(root.previewData.posts))
                parts.push(strings.t("preview.posts").arg(root.followersText(root.previewData.posts)))
              parts.push(strings.t("preview.inactive").arg(root.ageText(root.previewRow.inactive_days)))
              return parts.join(" · ")
            }
          }

          Label {
            width: parent.width
            visible: text.length > 0
            color: root.dim
            font.pixelSize: Style.font.caption
            wrapMode: Text.Wrap
            text: root.previewRow ? root.selectionReason(root.previewRow) : ""
          }

          Row {
            width: parent.width
            spacing: Style.space(8)
            Label {
              anchors.verticalCenter: parent.verticalCenter
              width: parent.width - previewOpenBtn.width - Style.space(8)
              color: root.dim
              font.pixelSize: Style.font.caption
              text: root.previewLoading ? root.t("preview.loading")
                : (root.previewData ? root.t("preview.live") : root.t("preview.cached"))
            }
            Button {
              id: previewOpenBtn
              bordered: true
              text: root.t("row.openProfile")
              onClicked: {
                if (!root.previewRow) return
                var handle = root.previewRow.handle
                root.hidePreview()
                Qt.openUrlExternally("https://x.com/" + handle)
              }
            }
          }
        }
      }

      // Click outside the context menu closes it.
      MouseArea {
        anchors.fill: parent
        z: 50
        visible: !!root.menuRow
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        onClicked: root.menuRow = null
      }
      Rectangle {
        id: contextMenu
        z: 51
        visible: !!root.menuRow
        x: Math.min(root.menuAt.x, content.width - width)
        y: Math.min(root.menuAt.y, content.height - height)
        width: Style.space(280)
        height: menuColumn.implicitHeight + Style.space(12)
        color: Commons.Color.popups.background
        border.color: Commons.Color.popups.border
        border.width: 1
        radius: Style.cornerRadius
        Column {
          id: menuColumn
          anchors { left: parent.left; right: parent.right; top: parent.top; margins: Style.space(6) }
          Label {
            width: parent.width
            leftPadding: Style.space(8)
            color: root.dim
            font.pixelSize: Style.font.caption
            text: root.menuRow ? "@" + root.menuRow.handle : ""
          }
          MenuItem {
            text: root.t("row.openProfile")
            onActivated: { var row = root.menuRow; root.menuRow = null; Qt.openUrlExternally("https://x.com/" + row.handle) }
          }
          MenuItem {
            text: root.menuRow && root.menuRow.kept ? root.t("row.unkeep") : root.t("row.keep")
            onActivated: { var row = root.menuRow; root.menuRow = null; root.setKeep(row, !row.kept) }
          }
          MenuItem {
            readonly property string block: root.unfollowBlockReason(root.menuRow)
            enabled: block === "" && !root.runActive
            text: block !== "" ? strings.t("menu.unfollowBlocked").arg(block)
              : root.menuConfirm ? root.unfollowConfirmText(root.menuRow) : root.t("menu.unfollowNow")
            danger: root.menuConfirm
            onActivated: { if (!root.menuConfirm) root.menuConfirm = true; else root.unfollowNow(root.menuRow) }
          }
        }
      }

      Column {
        id: body
        anchors.fill: parent
        spacing: Style.space(8)

        // Header: title, account selector, audit
        Row {
          width: parent.width
          spacing: Style.space(12)

          Dropdown {
            id: accountPicker
            objectName: "xAccountPicker"
            width: Style.space(220)
            showLabel: false
            value: root.account ? root.account.id : ""
            options: root.accounts.length ? root.accounts.map(function(entry) {
              return { value: entry.id, label: root.accountLabel(entry) }
            }) : [{ value: "", label: root.t(accountsProc.running ? "account.loading" : "account.none") }]
            enabled: root.accounts.length > 0
            onChanged: function(value) { root.chooseAccount(value) }
          }
          Item { width: Math.max(0, parent.width - accountPicker.width - auditButton.width - parent.spacing * 2); height: 1 }
          Button {
            id: auditButton
            objectName: "startAuditButton"
            anchors.verticalCenter: parent.verticalCenter
            bordered: true
            text: root.auditLaunching ? root.t("audit.starting") : root.t(root.auditActive ? "audit.stop" : "audit.start")
            enabled: !actionProc.running && (root.auditActive || (!!root.account && !!root.scanId && !root.loading))
            onClicked: root.auditActive ? root.stopAudit() : root.startAudit()
          }
        }

        Column {
          width: parent.width
          spacing: Style.space(3)
          Label {
            objectName: "xAuditProgressLabel"
            width: parent.width
            color: root.dim
            font.pixelSize: Style.font.caption
            wrapMode: Text.Wrap
            text: root.auditProgressText()
          }
          Controls.ProgressBar {
            objectName: "xAuditProgressBar"
            width: parent.width
            height: Style.space(8)
            visible: root.auditActive || root.auditLaunching
            from: 0
            to: Math.max(1, root.auditProgressTotal)
            value: root.auditProgressTotal > 0 ? Math.min(root.auditProgressValue, to) : 0
            indeterminate: root.auditProgressTotal === 0 && root.auditWaitSeconds === 0
            palette.highlight: root.accent
          }
        }

        Label {
          objectName: "xOperationStatus"
          width: parent.width
          visible: text !== ""
          color: root.failed || (root.audit && root.audit.state === "halted") ? root.accent : root.dim
          wrapMode: Text.Wrap
          maximumLineCount: 2
          text: root.auditLaunching ? "" : root.message || (root.audit && root.auditWaitSeconds === 0 ? root.audit.last_error || "" : "")
        }

        Row {
          spacing: Style.space(8)
          NavigationTab {
            objectName: "accountsTabButton"
            text: root.t("tab.accounts")
            selected: root.tab === "accounts"
            font.family: root.fontFamily
            onClicked: root.tab = "accounts"
          }
          NavigationTab {
            objectName: "historyTabButton"
            text: root.t("tab.history")
            selected: root.tab === "history"
            font.family: root.fontFamily
            onClicked: { root.tab = "history"; root.refreshHistory() }
          }
          NavigationTab {
            objectName: "aboutTabButton"
            text: root.t("tab.about")
            selected: root.tab === "about"
            font.family: root.fontFamily
            onClicked: root.tab = "about"
          }
        }

        // ---- Accounts tab
        Column {
          id: accountsTab
          visible: root.tab === "accounts"
          width: parent.width
          height: body.height - y
          spacing: Style.space(8)

          // Follow capacity & potential new follows strip.
          Rectangle {
            objectName: "followCapacityStrip"
            visible: !!root.account && (root.currentFollowingCount > 0 || root.ownFollowersCount > 0)
            width: parent.width
            height: capacityFlow.implicitHeight + Style.space(10)
            radius: Style.cornerRadius
            color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.05)
            border.color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.14)
            border.width: 1
            Flow {
              id: capacityFlow
              anchors { left: parent.left; right: parent.right; margins: Style.space(10); verticalCenter: parent.verticalCenter }
              spacing: Style.space(8)
              Label {
                font.pixelSize: Style.font.caption
                font.bold: true
                color: root.potentialNewFollows > 0 ? root.accent : root.fg
                text: root.potentialNewFollows > 0
                  ? strings.t("capacity.available").arg(Commons.I18n.formatNumber(root.potentialNewFollows))
                  : strings.t("capacity.over").arg(Commons.I18n.formatNumber(root.overFollowLimit))
              }
              Label {
                color: root.dim
                font.pixelSize: Style.font.caption
                wrapMode: Text.Wrap
                elide: Text.ElideNone
                width: Math.min(implicitWidth, capacityFlow.width)
                text: {
                  const fmt = Commons.I18n.formatNumber
                  var base = strings.t("capacity.detail")
                    .arg(fmt(root.currentFollowingCount))
                    .arg(fmt(root.estimatedFollowLimit))
                    .arg(fmt(root.ownFollowersCount))
                    .arg(fmt(root.unfollowedCount))
                  if (root.plannedUnfollowCount > 0) {
                    var after = root.projectedNewFollows > 0
                      ? strings.t("capacity.afterAvailable").arg(fmt(root.plannedUnfollowCount)).arg(fmt(root.projectedNewFollows))
                      : strings.t("capacity.afterOver").arg(fmt(root.plannedUnfollowCount)).arg(fmt(root.projectedOverLimit))
                    return base + "  ·  " + after
                  }
                  return base
                }
              }
            }
            HoverHandler { id: capacityHover }
            PanelToolTip {
              visible: capacityHover.hovered
              width: Math.min(implicitWidth, Style.space(460))
              text: root.t("capacity.help")
            }
          }

          Row {
            spacing: Style.space(12)
            Label { anchors.verticalCenter: parent.verticalCenter; width: Style.space(170); text: root.t("filter.inactive") }
            PanelSlider {
              anchors.verticalCenter: parent.verticalCenter
              width: Style.space(300)
              bar: root.bar
              minimum: 1; maximum: root.windowUnit === "days" ? 90 : (root.windowUnit === "weeks" ? 52 : 36)
              step: 1; integer: true
              value: root.windowValue
              onMoved: function(v) { root.windowValue = v }
              onReleased: function(v) { root.windowValue = v; root.filtersChanged() }
            }
            Label { anchors.verticalCenter: parent.verticalCenter; width: Style.space(50); text: Commons.I18n.formatNumber(root.windowValue) }
            ButtonGroup {
              anchors.verticalCenter: parent.verticalCenter
              options: [{ value: "days", label: root.t("unit.days") }, { value: "weeks", label: root.t("unit.weeks") }, { value: "months", label: root.t("unit.months") }]
              value: root.windowUnit
              onChanged: function(value) {
                root.windowValue = Math.max(1, Math.round(root.inactiveDays / root.unitDays[value]))
                root.windowUnit = value
                root.filtersChanged()
              }
            }
          }

          Row {
            spacing: Style.space(12)
            Label { anchors.verticalCenter: parent.verticalCenter; width: Style.space(170); text: root.t("filter.minFollowers") }
            PanelSlider {
              anchors.verticalCenter: parent.verticalCenter
              width: Style.space(300)
              bar: root.bar
              minimum: 0; maximum: 5000; step: 50; integer: true
              value: root.minFollowers
              onMoved: function(v) { root.minFollowers = v }
              onReleased: function(v) { root.minFollowers = v; root.filtersChanged() }
            }
            Label { anchors.verticalCenter: parent.verticalCenter; text: Commons.I18n.formatNumber(root.minFollowers) }
          }

          Row {
            spacing: Style.space(22)
            CheckRow {
              label: root.t("filter.verified")
              help: root.t("filter.verifiedHelp")
              checked: root.verified
              onToggled: { if (root.verified && !root.likely) return; root.verified = !root.verified; root.filtersChanged() }
            }
            CheckRow {
              label: root.t("filter.likely")
              help: root.t("filter.likelyHelp")
              checked: root.likely
              onToggled: { if (root.likely && !root.verified) return; root.likely = !root.likely; root.filtersChanged() }
            }
            CheckRow { label: root.t("filter.mutuals"); help: root.t("filter.locked"); checked: true; locked: true }
            CheckRow { label: root.t("filter.keep"); help: root.t("filter.locked"); checked: true; locked: true }
          }

          // Count and Unfollow / countdown
          Row {
            width: parent.width
            spacing: Style.space(12)

            Column {
              width: parent.width - unfollowRow.width - Style.space(12)
              Label {
                width: parent.width
                font.pixelSize: Style.font.subtitle
                font.bold: true
                text: root.view
                  ? strings.tn("count.selected", root.selectedCount).arg(Commons.I18n.formatNumber(root.selectedCount)).arg(Commons.I18n.formatNumber(root.view.counts.following_known))
                  : (root.loading ? root.t("status.loading") : root.t("status.noData"))
              }
              Label {
                width: parent.width
                color: root.dim
                font.pixelSize: Style.font.caption
                visible: !!root.view
                text: root.view ? strings.t("count.detail")
                  .arg(Commons.I18n.formatNumber(root.view.counts.selected_verified))
                  .arg(Commons.I18n.formatNumber(root.view.counts.selected_likely))
                  .arg(Commons.I18n.formatNumber(root.view.counts.follows_you))
                  .arg(Commons.I18n.formatNumber(root.view.counts.kept))
                  .arg(Commons.I18n.formatNumber(root.view.counts.activity_unknown)) : ""
              }
            }

            Row {
              id: unfollowRow
              spacing: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              Button {
                bordered: true
                active: root.armed || root.runActive
                enabled: root.runActive || root.selectedCount > 0
                text: root.runActive
                  ? strings.t("run.countdown").arg(Commons.I18n.formatNumber(root.run.remaining)).arg(Commons.I18n.formatNumber(root.run.total))
                  : (root.armed ? strings.t("run.confirm").arg(Commons.I18n.formatNumber(root.selectedCount)) : strings.t("run.unfollow").arg(Commons.I18n.formatNumber(root.selectedCount)))
                tooltipText: root.runActive && root.run.current ? "@" + root.plain(root.run.current.handle) : root.t("run.backupNote")
                onClicked: if (!root.runActive) root.unfollow()
              }
              Button {
                bordered: true
                visible: root.runActive || root.armed
                text: root.t("run.cancel")
                onClicked: root.runActive ? root.cancelRun() : (root.armed = false)
              }
            }
          }

          Label {
            width: parent.width
            visible: !!root.run && !root.runActive
            color: root.dim
            font.pixelSize: Style.font.caption
            text: root.run ? strings.t("run.last").arg(root.t("run.state." + root.run.state))
              .arg(Commons.I18n.formatNumber(root.run.confirmed)).arg(Commons.I18n.formatNumber(root.run.skipped))
              .arg(Commons.I18n.formatNumber(root.run.failed)).arg(root.run.halt_reason ? root.plain(root.run.halt_reason) : "") : ""
          }
          PanelSeparator { width: parent.width }

          Row {
            spacing: Style.space(10)
            Row {
              id: listSubTabs
              objectName: "listSubTabs"
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)
              NavigationTab {
                objectName: "subtabFolloweds"
                selected: root.listTab === "followeds"
                text: strings.t("rows.tabFolloweds").arg(Commons.I18n.formatNumber(root.rows.length))
                onClicked: {
                  root.listTab = "followeds"
                  root.rowConfirmId = ""
                  list.positionViewAtBeginning()
                }
              }
              NavigationTab {
                objectName: "subtabUnfollowQueue"
                selected: root.listTab === "queue"
                text: strings.t("rows.tabQueue").arg(Commons.I18n.formatNumber(root.queueTabCount))
                onClicked: {
                  root.listTab = "queue"
                  root.rowConfirmId = ""
                  list.positionViewAtBeginning()
                }
              }
              NavigationTab {
                objectName: "subtabUnfollowed"
                selected: root.listTab === "unfollowed"
                text: strings.t("rows.tabUnfollowed").arg(Commons.I18n.formatNumber(root.unfollowedCount))
                onClicked: {
                  root.listTab = "unfollowed"
                  root.rowConfirmId = ""
                  list.positionViewAtBeginning()
                }
              }
            }
            JumpButtons { anchors.verticalCenter: parent.verticalCenter; target: list }
            Label { anchors.verticalCenter: parent.verticalCenter; color: root.dim; font.pixelSize: Style.font.caption
              text: root.t("rows.legend") }
          }

          // Ad-hoc multi-select action bar (visible when 1+ accounts are checked).
          Rectangle {
            objectName: "bulkActionBar"
            visible: root.pickedCount > 0
            width: parent.width
            height: bulkRow.implicitHeight + Style.space(10)
            radius: Style.cornerRadius
            color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.12)
            border.color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.4)
            border.width: 1
            Row {
              id: bulkRow
              anchors { left: parent.left; leftMargin: Style.space(10); verticalCenter: parent.verticalCenter }
              spacing: Style.space(8)
              Label {
                anchors.verticalCenter: parent.verticalCenter
                font.bold: true
                color: root.accent
                text: strings.t("bulk.selected").arg(Commons.I18n.formatNumber(root.pickedCount))
              }
              Button {
                bordered: true
                visible: root.pickedAnyNotKept
                text: root.t("bulk.keep")
                onClicked: root.keepPicked(true)
              }
              Button {
                bordered: true
                visible: root.pickedAnyKept
                text: root.t("bulk.unkeep")
                onClicked: root.keepPicked(false)
              }
              Button {
                objectName: "bulkUnfollowButton"
                readonly property int eligibleCount: root.pickedUnfollowableRows.length
                bordered: true
                active: root.bulkConfirm
                enabled: eligibleCount > 0 && !root.runActive
                text: eligibleCount === 0
                  ? root.t("bulk.noneUnfollowable")
                  : root.bulkConfirm
                    ? ((root.pickedAnyMutual || root.pickedAnyProtected)
                        ? strings.t("bulk.unfollowConfirmNote").arg(Commons.I18n.formatNumber(eligibleCount)).arg(
                            (root.pickedAnyMutual && root.pickedAnyProtected) ? "mutuals & protected"
                              : (root.pickedAnyMutual ? "mutuals" : "protected"))
                        : strings.t("bulk.unfollowConfirm").arg(Commons.I18n.formatNumber(eligibleCount)))
                    : strings.t("bulk.unfollow").arg(Commons.I18n.formatNumber(eligibleCount))
                tooltipText: enabled ? root.t("run.backupNote") : ""
                onClicked: {
                  if (!root.bulkConfirm) root.bulkConfirm = true
                  else root.unfollowPicked()
                }
              }
              Button {
                bordered: true
                visible: root.bulkConfirm
                text: root.t("run.cancel")
                onClicked: root.bulkConfirm = false
              }
              Button {
                bordered: true
                text: root.t("bulk.clear")
                onClicked: root.clearPicked()
              }
            }
          }

          // Column headers, aligned with the row cells below.
          Row {
            spacing: Style.space(8)
            Item {
              width: Style.space(20)
              height: Style.space(16)
              Rectangle {
                anchors.centerIn: parent
                width: Style.space(14)
                height: Style.space(14)
                radius: 3
                color: root.pickedCount > 0 ? root.accent : "transparent"
                border.color: root.pickedCount > 0 ? root.accent : root.dim
                border.width: 1
                Label {
                  anchors.centerIn: parent
                  visible: root.pickedCount > 0
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                  font.bold: true
                  color: Commons.Color.popups.background
                  text: "−"
                }
              }
              MouseArea {
                anchors.fill: parent
                enabled: root.pickedCount > 0
                cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                onClicked: root.clearPicked()
              }
            }
            Repeater {
              model: [
                { key: "cols.index", sort: "index", defaultDesc: true, width: 48, right: true },
                { key: "cols.selected", sort: "selected", defaultDesc: true, width: 18, right: false },
                { key: "cols.account", sort: "account", defaultDesc: false, width: 170, right: false },
                { key: "cols.name", sort: "name", defaultDesc: false, width: 220, right: false },
                { key: "cols.followers", sort: "followers", defaultDesc: true, width: 80, right: true },
                { key: "cols.inactive", sort: "inactive", defaultDesc: true, width: 90, right: true },
                { key: "cols.flags", sort: "flags", defaultDesc: false, width: 90, right: false }
              ]
              Label {
                id: heading
                required property var modelData
                objectName: modelData.key
                readonly property bool activeSort: root.sortKey === modelData.sort
                readonly property string arrow: activeSort ? (root.sortDesc ? "▼" : "▲") : ""
                width: Style.space(modelData.width)
                horizontalAlignment: modelData.right ? Text.AlignRight : Text.AlignLeft
                color: activeSort ? root.accent : (headingMouse.containsMouse ? root.fg : root.dim)
                font.pixelSize: Style.font.caption
                font.bold: true
                text: modelData.sort === "selected" && activeSort
                  ? arrow
                  : (activeSort ? root.t(modelData.key) + " " + arrow : root.t(modelData.key))
                MouseArea {
                  id: headingMouse
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: {
                    root.toggleSort(modelData.sort, modelData.defaultDesc)
                    list.positionViewAtBeginning()
                  }
                }
                PanelToolTip {
                  objectName: "columnHeaderToolTip"
                  visible: headingMouse.containsMouse && (heading.truncated || modelData.sort === "selected")
                  text: root.t(modelData.key) + (heading.arrow ? " " + heading.arrow : "")
                }
              }
            }
          }

          ListView {
            id: list
            objectName: "followsList"
            width: parent.width
            height: Math.max(Style.space(120), accountsTab.height - y)
            clip: true
            model: root.shownRows
            boundsBehavior: Flickable.StopAtBounds
            Controls.ScrollBar.vertical: BigScrollBar {}
            Label {
              anchors.centerIn: parent
              visible: (root.listTab === "queue" || root.listTab === "unfollowed") && root.shownRows.length === 0 && !root.loading
              color: root.dim
              font.pixelSize: Style.font.body
              text: root.listTab === "unfollowed" ? root.t("rows.unfollowedEmpty") : root.t("rows.queueEmpty")
            }
            delegate: Column {
              id: follow
              required property var modelData
              required property int index
              width: list.width
              readonly property bool open: root.expandedId === modelData.id
              readonly property bool isPicked: !!root.pickedIds[modelData.id]
              readonly property bool isUnfollowed: !!modelData.unfollowed_at
              readonly property bool isUnfollowing: (root.runActive && ((root.run && root.run.current && root.run.current.id === modelData.id) || root.pendingUnfollowId === modelData.id)) || (actionProc.running && root.pendingUnfollowId === modelData.id)
              readonly property string selectionReason: root.selectionReason(modelData)

              MouseArea {
                id: followRow
                objectName: "followRow"
                width: parent.width - Style.space(14)
                height: Style.space(22)
                hoverEnabled: true
                acceptedButtons: Qt.LeftButton | Qt.RightButton
                onClicked: function(mouse) {
                  root.hidePreview()
                  if (mouse.button === Qt.RightButton) root.openMenu(modelData, this, mouse.x, mouse.y)
                  else if ((mouse.modifiers & (Qt.ControlModifier | Qt.ShiftModifier)) !== 0) {
                    root.togglePick(modelData, index, (mouse.modifiers & Qt.ShiftModifier) !== 0)
                  } else {
                    root.rowConfirmId = ""
                    root.expandedId = follow.open ? "" : modelData.id
                  }
                }
                Rectangle {
                  anchors.fill: parent
                  color: follow.isPicked ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, parent.containsMouse ? 0.2 : 0.14)
                    : (parent.containsMouse ? Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.08) : "transparent")
                }
                Row {
                  anchors.fill: parent
                  spacing: Style.space(8)
                  opacity: follow.isUnfollowed ? 0.52 : 1
                  Item {
                    width: Style.space(20)
                    height: parent.height
                    Rectangle {
                      anchors.centerIn: parent
                      width: Style.space(14)
                      height: Style.space(14)
                      radius: 3
                      color: follow.isPicked ? root.accent : "transparent"
                      border.color: follow.isPicked ? root.accent : root.dim
                      border.width: 1
                      Label {
                        anchors.centerIn: parent
                        visible: follow.isPicked
                        font.pixelSize: Math.max(9, Style.font.caption - 1)
                        font.bold: true
                        color: Commons.Color.popups.background
                        text: "✓"
                      }
                    }
                    MouseArea {
                      anchors.fill: parent
                      cursorShape: Qt.PointingHandCursor
                      onClicked: function(mouse) {
                        root.hidePreview()
                        root.togglePick(modelData, index, (mouse.modifiers & Qt.ShiftModifier) !== 0)
                      }
                    }
                  }
                  Label { width: Style.space(48); horizontalAlignment: Text.AlignRight; color: root.dim; font.pixelSize: Style.font.caption
                    text: Commons.I18n.formatNumber(index + 1) }
                  Label { width: Style.space(18)
                    text: follow.isUnfollowed ? "✕" : (follow.isUnfollowing ? "…" : (modelData.eligible ? "●" : "○"))
                    color: follow.isUnfollowed ? root.dim : ((follow.isUnfollowing || modelData.eligible) ? root.accent : root.dim)
                    font.pixelSize: Style.font.caption }
                  Label {
                    width: Style.space(170); text: "@" + modelData.handle; font.pixelSize: Style.font.caption; font.strikeout: follow.isUnfollowed
                    HoverHandler {
                      onHoveredChanged: {
                        if (hovered) root.schedulePreview(modelData, followRow, 0)
                        else root.cancelPendingPreview(modelData)
                      }
                    }
                  }
                  Label {
                    width: Style.space(220); text: modelData.name; color: root.dim; font.pixelSize: Style.font.caption; font.strikeout: follow.isUnfollowed
                    HoverHandler {
                      onHoveredChanged: {
                        if (hovered) root.schedulePreview(modelData, followRow, 0)
                        else root.cancelPendingPreview(modelData)
                      }
                    }
                  }
                  Label { objectName: "followersCell"; width: Style.space(80); horizontalAlignment: Text.AlignRight; font.pixelSize: Style.font.caption; font.strikeout: follow.isUnfollowed
                    text: root.followersText(modelData.followers) }
                  Label { width: Style.space(90); horizontalAlignment: Text.AlignRight; font.pixelSize: Style.font.caption; font.strikeout: follow.isUnfollowed; text: root.ageText(modelData.inactive_days) }
                  Label { width: Style.space(90); font.pixelSize: Style.font.caption; text: root.flags(modelData) }
                }
                Rectangle {
                  visible: follow.isUnfollowed
                  anchors.verticalCenter: parent.verticalCenter
                  x: Style.space(56)
                  width: parent.width - Style.space(64)
                  height: 1
                  color: Qt.rgba(root.dim.r, root.dim.g, root.dim.b, 0.55)
                }
                PanelToolTip {
                  objectName: "selectionReasonToolTip"
                  x: Style.space(78)
                  width: Math.min(implicitWidth, Style.space(450))
                  visible: followRow.containsMouse && !follow.open && !root.menuRow && !root.previewRow && text.length > 0
                  text: follow.selectionReason
                }
              }
              Column {
                visible: follow.open
                width: parent.width
                leftPadding: Style.space(82)
                spacing: Style.space(4)
                Label { width: parent.width - Style.space(26); wrapMode: Text.Wrap; font.pixelSize: Style.font.caption; color: root.dim
                  text: strings.t("row.detail").arg(root.dateText(modelData.last_activity_at)).arg(root.t("evidence." + (modelData.evidence || "unknown")))
                    .arg(root.dateText(modelData.profile_observed_at || modelData.observed_at)) }
                Label { objectName: "selectionReasonDetail"; width: parent.width - parent.leftPadding - Style.space(26)
                  wrapMode: Text.Wrap; elide: Text.ElideNone; font.pixelSize: Style.font.caption; color: root.dim
                  visible: text.length > 0
                  text: follow.selectionReason }
                Row {
                  spacing: Style.space(8)
                  Button { bordered: true; text: root.t("row.openProfile"); onClicked: Qt.openUrlExternally("https://x.com/" + modelData.handle) }
                  Button { bordered: true; text: modelData.kept ? root.t("row.unkeep") : root.t("row.keep"); onClicked: root.setKeep(modelData, !modelData.kept) }
                  Button {
                    objectName: "rowUnfollowNowButton"
                    readonly property string block: root.unfollowBlockReason(modelData)
                    readonly property bool confirming: root.rowConfirmId === modelData.id
                    bordered: true
                    active: confirming
                    enabled: block === "" && !root.runActive
                    text: block !== "" ? strings.t("menu.unfollowBlocked").arg(block)
                      : confirming ? root.unfollowConfirmText(modelData) : root.t("menu.unfollowNow")
                    tooltipText: enabled ? root.t("run.backupNote") : ""
                    onClicked: {
                      if (!confirming) root.rowConfirmId = modelData.id
                      else root.unfollowNow(modelData)
                    }
                  }
                  Button {
                    bordered: true
                    visible: root.rowConfirmId === modelData.id
                    text: root.t("run.cancel")
                    onClicked: root.rowConfirmId = ""
                  }
                }
              }
            }
          }
        }

        // ---- About tab: what OmaXCtl and x_tool do, and how.
        Flickable {
          id: aboutTab
          visible: root.tab === "about"
          width: parent.width
          height: body.height - y
          clip: true
          contentHeight: aboutColumn.implicitHeight
          boundsBehavior: Flickable.StopAtBounds
          Controls.ScrollBar.vertical: Controls.ScrollBar { policy: Controls.ScrollBar.AsNeeded }

          Column {
            id: aboutColumn
            width: aboutTab.width - Style.space(18)
            spacing: Style.space(6)
            Repeater {
              model: ["intro", "audit", "filters", "unfollow", "now", "safety", "history", "keys", "data", "risk"]
              Column {
                required property string modelData
                width: aboutColumn.width
                spacing: Style.space(2)
                topPadding: modelData === "intro" ? 0 : Style.space(8)
                Label {
                  width: parent.width
                  visible: modelData !== "intro"
                  font.bold: true
                  text: root.t("about." + modelData + ".title")
                }
                Label {
                  width: parent.width
                  wrapMode: Text.Wrap
                  elide: Text.ElideNone
                  color: modelData === "intro" ? root.fg : root.dim
                  font.pixelSize: Style.font.body
                  lineHeight: 1.15
                  text: root.t("about." + modelData + ".body")
                }
              }
            }
          }
        }

        // ---- History tab
        Row {
          visible: root.tab === "history"
          width: parent.width
          spacing: Style.space(12)

          ListView {
            id: historyList
            width: Style.space(330)
            height: Style.space(520)
            clip: true
            model: root.history
            delegate: MouseArea {
              required property var modelData
              width: historyList.width
              height: Style.space(48)
              hoverEnabled: true
              onClicked: root.showBackup(modelData.backup_id)
              Rectangle {
                anchors.fill: parent
                color: root.backup && root.backup.backup_id === modelData.backup_id ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.18)
                  : (parent.containsMouse ? Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.08) : "transparent")
              }
              Column {
                anchors.fill: parent
                anchors.margins: Style.space(4)
                Label { width: parent.width; font.pixelSize: Style.font.caption; font.bold: true; text: root.dateText(modelData.created_at) }
                Label { width: parent.width; font.pixelSize: Style.font.caption; color: root.dim
                  text: strings.t("history.line").arg(Commons.I18n.formatNumber(modelData.selected_count)).arg(Commons.I18n.formatNumber(modelData.following_count))
                    .arg(modelData.run ? root.t("run.state." + modelData.run.state) : "—").arg(modelData.run ? Commons.I18n.formatNumber(modelData.run.confirmed) : "0") }
              }
            }
            Label { visible: root.history.length === 0; text: root.t("history.empty"); color: root.dim }
          }

          Column {
            width: parent.width - historyList.width - Style.space(12)
            spacing: Style.space(6)
            Label {
              width: parent.width
              font.bold: true
              text: root.backup ? strings.t("backup.title").arg(root.dateText(root.backup.created_at)).arg(root.backup.hash_ok ? root.t("backup.hashOk") : root.t("backup.hashBad")) : root.t("backup.pick")
            }
            Label {
              width: parent.width
              visible: !!root.backup
              color: root.dim
              font.pixelSize: Style.font.caption
              text: root.backup ? strings.t("backup.filters").arg(Commons.I18n.formatNumber(root.backup.filters.inactive_days))
                .arg(Commons.I18n.formatNumber(root.backup.filters.min_followers)).arg(Commons.I18n.formatNumber(root.backup.keep_list.length)) : ""
            }
            ListView {
              id: backupRows
              width: parent.width
              height: Math.max(Style.space(120), body.height - backupRows.mapToItem(body, 0, 0).y)
              clip: true
              Controls.ScrollBar.vertical: BigScrollBar {}
              model: root.backup ? root.backup.rows : []
              delegate: Row {
                required property var modelData
                width: backupRows.width
                height: Style.space(20)
                spacing: Style.space(8)
                Label { width: Style.space(18); font.pixelSize: Style.font.caption; text: modelData.selected ? "●" : "○"; color: modelData.selected ? root.accent : root.dim }
                Label { width: Style.space(170); font.pixelSize: Style.font.caption; text: "@" + modelData.handle }
                Label { width: Style.space(80); font.pixelSize: Style.font.caption; horizontalAlignment: Text.AlignRight
                  text: root.followersText(modelData.followers) }
                Label { width: parent.width - Style.space(310); font.pixelSize: Style.font.caption; color: root.dim
                  text: modelData.result ? root.t("result." + modelData.result) + (modelData.result_reason ? " · " + root.plain(modelData.result_reason) : "") : "" }
              }
            }
          }
        }
      }
    }
  }
}
