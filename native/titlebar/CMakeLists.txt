cmake_minimum_required(VERSION 3.21)
project(OmaXCtlWindowIdentity LANGUAGES CXX)

set(CMAKE_AUTOMOC ON)
find_package(Qt6 REQUIRED COMPONENTS Qml WaylandClientPrivate)

add_library(omaxctl_window_identity MODULE windowidentity.cpp)
target_link_libraries(omaxctl_window_identity PRIVATE Qt6::Qml Qt6::WaylandClientPrivate)

install(TARGETS omaxctl_window_identity LIBRARY DESTINATION .)
install(FILES qmldir TitlebarIdentity.qml DESTINATION .)
