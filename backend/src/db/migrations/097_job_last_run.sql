-- HA: one row per background job, so only one node runs each interval (see src/shared/job-lock.ts).
CREATE TABLE IF NOT EXISTS job_last_run (
  job_key TEXT PRIMARY KEY,
  last_started_at TIMESTAMPTZ NOT NULL
);
