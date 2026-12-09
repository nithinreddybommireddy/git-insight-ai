\set ON_ERROR_STOP on
CREATE ROLE anon;
CREATE ROLE authenticated;
CREATE ROLE service_role BYPASSRLS;
CREATE ROLE gitinsight_auth_app;
CREATE ROLE gitinsight_github_app;
CREATE ROLE gitinsight_analytics_app;
CREATE SCHEMA gitinsight_auth;
CREATE SCHEMA gitinsight_github;
SET search_path = gitinsight_auth;
\ir auth-initial.sql
SET search_path = gitinsight_github;
\ir github-initial.sql
SET search_path = public;
\ir auth-initial.sql
\ir github-initial.sql
GRANT SELECT ON ALL TABLES IN SCHEMA public TO anon, authenticated;
GRANT SELECT (password) ON public.users TO service_role;
GRANT UPDATE ON ALL SEQUENCES IN SCHEMA public TO service_role;

INSERT INTO gitinsight_auth.users (id, email, password, role, enabled, name, created_at)
VALUES (1, 'first@example.test', 'fixture-old-one', 'RECRUITER', true, 'First', now()),
       (2, 'second@example.test', 'fixture-old-two', 'USER', false, 'Second', now()),
       (3, 'third@example.test', 'fixture-old-three', 'USER', true, 'Third', now());
INSERT INTO public.users (id, email, password, role, enabled, name, created_at, github_id, github_username)
VALUES (1, 'new@example.test', 'fixture-new', 'USER', true, 'New', now(), 501, 'fixture-new'),
       (2, 'first@example.test', 'fixture-recent-one', 'USER', false, 'First', now(), 502, 'fixture-first'),
       (3, 'second@example.test', 'fixture-recent-two', 'RECRUITER', true, 'Second', now(), NULL, NULL);

INSERT INTO gitinsight_auth.recruiter_notes (id, recruiter_id, candidate_username, content, created_at, updated_at)
VALUES (1, 1, 'candidate', 'prior note', now(), now());
INSERT INTO public.recruiter_notes (id, recruiter_id, candidate_username, content, created_at, updated_at)
VALUES (1, 2, 'candidate', 'recent note', now(), now());
INSERT INTO public.saved_candidates (id, recruiter_id, candidate_username, bookmarked, created_at, updated_at)
VALUES (1, 2, 'candidate', true, now(), now());
INSERT INTO public.password_reset_tokens (id, user_id, token_hash, used, created_at, expires_at)
VALUES (1, 1, 'fixture-reset', true, now(), now());
INSERT INTO public.job_match_jobs (id, recruiter_id, status, ai_enabled, failed, processed, total, created_at, updated_at, result_json)
VALUES (1, 2, 'COMPLETED', false, 0, 1, 1, now(), now(), '{"fixture":true}');
INSERT INTO public.score_history
    (id, owner_id, username, created_at, collaboration, commit_frequency, contribution_consistency,
     contribution_recency, language_count, language_diversity, maintenance, open_source_impact,
     overall_score, popularity, repository_health, repository_quality, total_forks, total_repositories, total_stars)
SELECT id, owner_id, username, now(), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
FROM (VALUES (1, 1, 'new-owner'), (2, 2, 'canonical-owner'), (3, NULL, 'legacy')) fixture(id, owner_id, username);
ALTER SEQUENCE gitinsight_auth.recruiter_notes_id_seq RESTART WITH 50;
