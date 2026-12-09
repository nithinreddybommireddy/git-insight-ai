-- Run as the database administrator after explicitly provisioning these three
-- LOGIN roles with unique passwords through psql's \password prompt.
\set ON_ERROR_STOP on
BEGIN;

GRANT USAGE ON SCHEMA gitinsight_auth TO gitinsight_auth_app;
GRANT SELECT, INSERT, UPDATE ON
    gitinsight_auth.users, gitinsight_auth.job_match_jobs
TO gitinsight_auth_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON
    gitinsight_auth.password_reset_tokens, gitinsight_auth.recruiter_notes, gitinsight_auth.saved_candidates
TO gitinsight_auth_app;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA gitinsight_auth TO gitinsight_auth_app;

GRANT USAGE ON SCHEMA gitinsight_github TO gitinsight_github_app;
GRANT SELECT, INSERT ON gitinsight_github.score_history TO gitinsight_github_app;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA gitinsight_github TO gitinsight_github_app;

GRANT USAGE ON SCHEMA gitinsight_analytics TO gitinsight_analytics_app;

COMMIT;
