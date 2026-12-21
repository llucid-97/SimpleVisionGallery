<!-- Target audience: agents -->
# Generated native regression suite

Run `tests/run_native_transitions.py` through `agent_queue_mcp` on an exclusive host. Set `GALLERY_SIMULATOR_UDID` to a task-owned, shut-down visionOS Simulator, `GALLERY_GENERATED_TEST_BUNDLE` to a dedicated generated-data-only app bundle, and `GALLERY_SIMULATOR_TEST_TEAM` to the local signing team identifier. The runner builds a fresh copy of production source, installs and runs generated PhotoKit fixtures, then shuts down only the simulator it booted. Keep generated fixtures off personal libraries and Pali.

The suite checks Photos queue behavior across two viewer windows, delayed shared preparation, failures, exact item IDs, and warm navigation. A timeout or failed step is a failure. Timing uses programmatic actions and CADisplayLink. It does not prove headset appearance, hand-response time, or user comfort.
