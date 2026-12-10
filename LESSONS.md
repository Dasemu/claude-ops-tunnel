# Lessons

- bats: a bare `! cmd` never fails a test. Use `! cmd || false` or `run ! cmd`.
- Containers without an init that reaps children leave killed supervisors as zombies;
  tests must accept state `Z` when checking that a process is gone.
