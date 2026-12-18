# Spec Delta

## ADDED Requirements

### Requirement: Pull request gates invoke the pinned test harness
Migrated pull-request gates SHALL run their suites through the repository's pinned test harness at their declared tiers, and each pull-request CI job SHALL invoke the same harness entry point as its declared repository check, so a failing scenario is identified individually in the pull request check without changing the secret-free gate set or job permissions.

#### Scenario: A migrated gate reports its scenarios individually
- **WHEN** a migrated suite or compatibility gate fails in pull-request CI
- **THEN** the pull request check shows the failing scenario and assertion from the harness output, not only a whole-file failure

#### Scenario: CI job and declared check share an entry point
- **WHEN** a migrated suite runs from its declared check and from pull-request CI
- **THEN** both invoke the same harness entry point and report the same scenario set

#### Scenario: The secret-free gate set and permissions stay intact
- **WHEN** pull-request CI runs after the harness migration
- **THEN** the existing gates still run with no secrets and their permissions are unchanged, with only the harness entry points changing
