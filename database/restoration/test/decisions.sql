INSERT INTO approved_duplicates
SELECT p.id, a.id, p.xmin, a.xmin, CASE WHEN p.id = 2 THEN 'public' ELSE 'canonical' END
FROM public.users p JOIN gitinsight_auth.users a USING (email);

INSERT INTO approved_public_only_accounts
SELECT id, xmin FROM public.users WHERE email = 'new@example.test';

INSERT INTO approved_public_score_owners
SELECT id, owner_id, CASE WHEN id = 1 THEN 'public' ELSE 'canonical' END, xmin
FROM public.score_history WHERE owner_id IS NOT NULL;
