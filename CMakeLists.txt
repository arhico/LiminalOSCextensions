# The extensions shipped with LiminalOSC, built by its CMakeLists (add_subdirectory) with losc_add_extension (a shared
# library) and losc_add_script (Lua scripts), into its build/<config>/extensions/.

losc_add_extension(example)
losc_add_script(example)
losc_add_script(esp32cardtable)

# the card detector: the board's detector (its lib/, a submodule) and cJSON
set(board "${CMAKE_CURRENT_SOURCE_DIR}/carddetect/External/CardDetector/lib")
set(cjson "${CMAKE_CURRENT_SOURCE_DIR}/carddetect/External/cJSON")
set(detector_sources
    "${board}/detect/detector.cpp" "${board}/cards/find.cpp" "${board}/cards/read.cpp" "${board}/cards/level.cpp"
    "${board}/cards/colour.cpp" "${board}/net/net.cpp" "${board}/patch/patch.cpp" "${board}/jpeg/tjpgd.c")
losc_add_extension(carddetect)
target_sources(carddetect PRIVATE ${detector_sources} "${cjson}/cJSON.c")
# no decks folder set: the trainer's (it saves a trained deck as work/<deck>)
target_compile_definitions(carddetect PRIVATE CARDDETECT_WORK="${CMAKE_CURRENT_SOURCE_DIR}/carddetect/External/CardDetector/work")
target_include_directories(carddetect PRIVATE "${board}/detect" "${board}/cards" "${board}/net" "${board}/patch" "${board}/jpeg" "${cjson}")
set_target_properties(carddetect PROPERTIES CXX_STANDARD 17 CXX_STANDARD_REQUIRED ON)
find_package(Threads REQUIRED)
target_link_libraries(carddetect PRIVATE Threads::Threads)
if(NOT MSVC)
    # the picture work: optimised in every build (a Debug detector takes seconds a frame)
    set_source_files_properties(${detector_sources} PROPERTIES COMPILE_OPTIONS "-O2")
endif()
