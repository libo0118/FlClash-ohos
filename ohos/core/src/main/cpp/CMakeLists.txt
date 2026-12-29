cmake_minimum_required(VERSION 3.22.1)

project("core")

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_SKIP_RPATH TRUE)
set(CMAKE_SKIP_BUILD_RPATH TRUE)

message("CMAKE_SOURCE_DIR ${CMAKE_SOURCE_DIR}")
message("CMAKE_BUILD_TYPE ${CMAKE_BUILD_TYPE}")

if (NOT "${CMAKE_BUILD_TYPE}" STREQUAL "Debug")
    set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type" FORCE)
    add_compile_options(-O3 -g0 -fno-exceptions -fno-rtti)
    add_link_options(-Wl,--gc-sections,--strip-all,--exclude-libs,ALL)
else ()
    add_compile_options(-fno-exceptions -fno-rtti)
endif ()

set(LIB_CONCORD_DIR "${CMAKE_SOURCE_DIR}/../../../libs/${OHOS_ARCH}")
set(LIB_CONCORD_PATH "${LIB_CONCORD_DIR}/libconcord.so")

message("LIB_CONCORD_PATH ${LIB_CONCORD_PATH}")

add_library(${CMAKE_PROJECT_NAME} SHARED
        napi_init.cpp)

set_target_properties(${CMAKE_PROJECT_NAME} PROPERTIES
        SKIP_BUILD_RPATH TRUE
        BUILD_WITH_INSTALL_RPATH FALSE)

if (EXISTS ${LIB_CONCORD_PATH})
    message("Found libconcord.so for ABI ${OHOS_ARCH}")
    target_compile_definitions(${CMAKE_PROJECT_NAME} PRIVATE HAVE_CONCORD=1)
    target_link_directories(${CMAKE_PROJECT_NAME} PRIVATE ${LIB_CONCORD_DIR})
    target_link_libraries(${CMAKE_PROJECT_NAME} PRIVATE
            libace_napi.z.so
            libhilog_ndk.z.so
            concord)
else ()
    message(WARNING "libconcord.so not found for ABI ${OHOS_ARCH}; building core stub without HAVE_CONCORD")
    target_link_libraries(${CMAKE_PROJECT_NAME} PRIVATE
            libace_napi.z.so
            libhilog_ndk.z.so)
endif ()
