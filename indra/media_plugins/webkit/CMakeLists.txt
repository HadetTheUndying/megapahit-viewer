# -*- cmake -*-

project(media_plugin_webkit)

include(Boost)
include(00-Common)
include(LLCommon)
include(LLWindow)
include(Linking)
include(PluginAPI)

### media_plugin_webkit (macOS only)

add_library(media_plugin_webkit
    SHARED
    media_plugin_webkit.mm
    )

set_source_files_properties(media_plugin_webkit.mm
    PROPERTIES
    COMPILE_OPTIONS "-fobjc-arc"
    SKIP_PRECOMPILE_HEADERS ON
    )

find_library(COCOA_LIBRARY Cocoa)
find_library(WEBKIT_LIBRARY WebKit)
find_library(NETWORK_LIBRARY Network)

target_link_libraries(media_plugin_webkit
    media_plugin_base
    ${COCOA_LIBRARY}
    ${WEBKIT_LIBRARY}
    ${NETWORK_LIBRARY}
    )

# Don't prepend 'lib' to the library name, and don't embed a full path in the library's install name
set_target_properties(media_plugin_webkit
    PROPERTIES
    PREFIX ""
    BUILD_WITH_INSTALL_RPATH 1
    INSTALL_RPATH "@executable_path/../Frameworks"
    LINK_FLAGS "-exported_symbols_list ${CMAKE_CURRENT_SOURCE_DIR}/../base/media_plugin_base.exp"
    )

  if (DARWIN_USE_HOMEBREW)
    # Homebrew Boost has no -mt suffix and no libboost_system. iconv, expat,
    # and zlib resolve to macOS system dylibs and stay absolute.
    add_custom_command(TARGET ${PROJECT_NAME}
      POST_BUILD COMMAND ${CMAKE_INSTALL_NAME_TOOL}
          -change "${DARWIN_NGHTTP2_PREFIX}/lib/libnghttp2.14.dylib" "@loader_path/libnghttp2.14.dylib"
          -change "${DARWIN_APRUTIL_PREFIX}/lib/libaprutil-1.0.dylib" "@loader_path/libaprutil-1.0.dylib"
          -change "${DARWIN_APR_PREFIX}/lib/libapr-1.0.dylib" "@loader_path/libapr-1.0.dylib"
          -change "${DARWIN_BOOST_PREFIX}/lib/libboost_context.dylib" "@loader_path/libboost_context.dylib"
          -change "${DARWIN_BOOST_PREFIX}/lib/libboost_fiber.dylib" "@loader_path/libboost_fiber.dylib"
          -change "${DARWIN_BOOST_PREFIX}/lib/libboost_filesystem.dylib" "@loader_path/libboost_filesystem.dylib"
          -change "${DARWIN_BOOST_PREFIX}/lib/libboost_process.dylib" "@loader_path/libboost_process.dylib"
          -change "${DARWIN_BOOST_PREFIX}/lib/libboost_program_options.dylib" "@loader_path/libboost_program_options.dylib"
          -change "${DARWIN_BOOST_PREFIX}/lib/libboost_thread.dylib" "@loader_path/libboost_thread.dylib"
          -change "${DARWIN_BOOST_PREFIX}/lib/libboost_url.dylib" "@loader_path/libboost_url.dylib"
          -change "${DARWIN_BOOST_PREFIX}/lib/libboost_regex.dylib" "@loader_path/libboost_regex.dylib"
          -change "${DARWIN_BOOST_PREFIX}/lib/libSDL3.0.dylib" "@loader_path/libSDL3.0.dylib"
          "$<TARGET_FILE:${PROJECT_NAME}>"
      VERBATIM
      COMMENT "Fixing paths to WebKit media plugin dependencies"
    )
  else ()
    add_custom_command(TARGET ${PROJECT_NAME}
      POST_BUILD COMMAND ${CMAKE_INSTALL_NAME_TOOL}
          -change "/opt/local/lib/libnghttp2.14.dylib" "@loader_path/libnghttp2.14.dylib"
          -change "/opt/local/lib/libaprutil-1.0.dylib" "@loader_path/libaprutil-1.0.dylib"
          -change "/opt/local/lib/libiconv.2.dylib" "@loader_path/libiconv.2.dylib"
          -change "/opt/local/lib/libapr-1.0.dylib" "@loader_path/libapr-1.0.dylib"
          -change "/opt/local/lib/libz.1.dylib" "@loader_path/libz.1.dylib"
          -change "/opt/local/libexec/boost/1.88/lib/libboost_context-mt.dylib" "@loader_path/libboost_context-mt.dylib"
          -change "/opt/local/libexec/boost/1.88/lib/libboost_fiber-mt.dylib" "@loader_path/libboost_fiber-mt.dylib"
          -change "/opt/local/libexec/boost/1.88/lib/libboost_filesystem-mt.dylib" "@loader_path/libboost_filesystem-mt.dylib"
          -change "/opt/local/libexec/boost/1.88/lib/libboost_process-mt.dylib" "@loader_path/libboost_process-mt.dylib"
          -change "/opt/local/libexec/boost/1.88/lib/libboost_program_options-mt.dylib" "@loader_path/libboost_program_options-mt.dylib"
          -change "/opt/local/libexec/boost/1.88/lib/libboost_thread-mt.dylib" "@loader_path/libboost_thread-mt.dylib"
          -change "/opt/local/libexec/boost/1.88/lib/libboost_url-mt.dylib" "@loader_path/libboost_url-mt.dylib"
          -change "/opt/local/libexec/boost/1.88/lib/libboost_regex-mt.dylib" "@loader_path/libboost_regex-mt.dylib"
          -change "/opt/local/libexec/boost/1.88/lib/libboost_system-mt.dylib" "@loader_path/libboost_system-mt.dylib"
          -change "/opt/local/lib/libexpat.1.dylib" "@loader_path/libexpat.1.dylib"
          -change "/opt/local/lib/libSDL3.0.dylib" "@loader_path/libSDL3.0.dylib"
          "$<TARGET_FILE:${PROJECT_NAME}>"
      VERBATIM
      COMMENT "Fixing paths to WebKit media plugin dependencies"
    )
  endif ()

if (CMAKE_BUILD_TYPE MATCHES Release)
  add_custom_command(
    TARGET ${PROJECT_NAME} POST_BUILD
    COMMAND ${CMAKE_STRIP} -x "$<TARGET_FILE:${PROJECT_NAME}>"
    )
endif ()

if (INSTALL)
    install(TARGETS ${PROJECT_NAME} DESTINATION SLPlugin.app/Contents/Frameworks)
endif ()
