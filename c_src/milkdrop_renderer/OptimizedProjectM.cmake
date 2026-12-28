# Keep the pristine pinned source available for incremental builds and
# benchmark controls. Re-stage whenever the pin or patch series changes.
find_package(Git REQUIRED)
set(_optimized_src "${CMAKE_CURRENT_BINARY_DIR}/projectm-optimized")
set(_stamp "${PROJECTM_REF}")
foreach(_name borrow-output feedback direct-output folded-flips tile-discard mesh-arithmetic mesh-invariants mesh-math classic-direct neon-mesh)
    set(_patch "${CMAKE_CURRENT_LIST_DIR}/${_name}.patch")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_patch}")
    file(SHA256 "${_patch}" _hash)
    string(APPEND _stamp "-${_hash}")
    list(APPEND _patches "${_patch}")
endforeach()

if(EXISTS "${_optimized_src}/.patches")
    file(READ "${_optimized_src}/.patches" _previous)
endif()
if(FETCHCONTENT_SOURCE_DIR_PROJECTM OR NOT _previous STREQUAL _stamp)
    file(REMOVE_RECURSE "${_optimized_src}")
    file(COPY "${projectm_SOURCE_DIR}/" DESTINATION "${_optimized_src}" PATTERN ".git" EXCLUDE)
    foreach(_patch IN LISTS _patches)
        execute_process(
            COMMAND "${CMAKE_COMMAND}" -E env "GIT_CEILING_DIRECTORIES=${CMAKE_CURRENT_BINARY_DIR}"
                    "${GIT_EXECUTABLE}" apply --whitespace=nowarn "${_patch}"
            WORKING_DIRECTORY "${_optimized_src}" COMMAND_ERROR_IS_FATAL ANY)
    endforeach()
    if(NOT FETCHCONTENT_SOURCE_DIR_PROJECTM)
        file(WRITE "${_optimized_src}/.patches" "${_stamp}")
    endif()
endif()
