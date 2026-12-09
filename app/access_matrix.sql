-- Bound by the report-specific Security Access policy before this query runs.
WITH scoped_users AS MATERIALIZED (
    SELECT u.user_id, u.display_name, u.email, u.active,
           CASE WHEN nullif(trim(u.email),'') IS NULL THEN 'id:' || u.user_id
                ELSE 'email:' || lower(trim(u.email)) END AS principal
    FROM analytics_reporting.authorized_user_audiences u
    WHERE u.client_key = %(client)s AND u.admin_role_key = %(admin_role)s
      AND u.audience_key = %(audience)s
), people AS (
    SELECT DISTINCT ON (principal) principal, display_name, email, active
    FROM scoped_users ORDER BY principal, display_name, user_id
), artifacts AS (
    SELECT artifact_key, display_name, active
    FROM analytics_reporting.reportable_artifacts
    WHERE client_key = %(client)s AND admin_role_key = %(admin_role)s
),
group_people AS (
    SELECT u.user_id, u.display_name, u.email,
           CASE WHEN nullif(trim(u.email),'') IS NULL THEN 'id:' || u.user_id
                ELSE 'email:' || lower(trim(u.email)) END AS principal
    FROM analytics_reporting.active_user_audiences u
    WHERE u.client_key = %(client)s AND u.admin_role_key = %(admin_role)s
      AND u.audience_key = %(audience)s AND (%(audience)s = 'all'
          OR EXISTS (SELECT FROM scoped_users visible WHERE visible.user_id = u.user_id))
), memberships AS (
    SELECT m.group_key, u.principal, min(u.display_name) AS display_name, min(u.email) AS email
    FROM public.security_group_members m JOIN group_people u USING (user_id)
    WHERE m.client_key = %(client)s AND (m.expires_at IS NULL OR m.expires_at > now())
    GROUP BY m.group_key,u.principal
), visible_groups AS (
    SELECT g.group_key, g.group_name, g.active
    FROM public.security_groups g
    WHERE g.client_key = %(client)s
      AND (%(audience)s = 'all' OR EXISTS (
          SELECT FROM memberships m WHERE m.group_key = g.group_key))
), group_roles AS (
    SELECT g.group_key, r.role_key
    FROM visible_groups g JOIN public.security_group_roles r USING (group_key)
    WHERE r.client_key = %(client)s AND (r.expires_at IS NULL OR r.expires_at > now())
), assignments AS (
    SELECT DISTINCT a.role_key, a.source, a.group_key, u.principal
    FROM analytics_reporting.effective_assignments a JOIN scoped_users u USING (user_id)
    WHERE a.client_key = %(client)s AND a.admin_role_key = %(admin_role)s
), visible_roles AS (
    SELECT role_key FROM assignments UNION SELECT role_key FROM group_roles
    UNION SELECT role_key FROM public.security_user_roles
      WHERE %(audience)s = 'all' AND client_key = %(client)s
        AND (expires_at IS NULL OR expires_at > now())
    UNION SELECT role_key FROM public.security_role_permissions
      WHERE %(audience)s = 'all' AND split_part(resource_key, ':', 1) = 'artifact'
        AND split_part(resource_key, ':', 2) = %(client)s
), subjects AS (
    SELECT principal AS key, display_name AS name, email AS login, active
    FROM people WHERE %(perspective)s = 'users'
    UNION ALL SELECT artifact_key, display_name, NULL, active
    FROM artifacts WHERE %(perspective)s = 'artifacts'
    UNION ALL SELECT r.role_key, r.role_name, NULL, true
    FROM public.security_roles r JOIN visible_roles v USING (role_key)
    WHERE %(perspective)s = 'roles'
    UNION ALL SELECT group_key, group_name, NULL, active
    FROM visible_groups WHERE %(perspective)s = 'groups'
), filtered AS MATERIALIZED (
    SELECT * FROM subjects WHERE strpos(lower(name), %(search)s) > 0
        OR strpos(lower(coalesce(login, key)), %(search)s) > 0
), page AS (
    SELECT * FROM filtered ORDER BY lower(name), key LIMIT 50 OFFSET %(offset)s
), grants AS (
    SELECT DISTINCT u.principal, e.artifact_key, e.role_key, e.source, e.group_key,
           e.permission_key, e.resource_key, e.assigned_view, e.assigned_run
    FROM analytics_reporting.artifact_access_edges e JOIN scoped_users u USING (user_id)
    WHERE e.client_key = %(client)s AND e.admin_role_key = %(admin_role)s
      AND (%(perspective)s = 'users' AND u.principal IN (SELECT key FROM page)
        OR %(perspective)s = 'artifacts' AND e.artifact_key IN (SELECT key FROM page))
), user_artifact_details AS (
    SELECT principal, artifact_key, bool_or(assigned_view) AS assigned_view,
           bool_or(assigned_run) AS assigned_run,
           array_agg(jsonb_build_object('role',role_key,'source',source,'group',group_key,
                     'permission',permission_key,'resource',resource_key)
                     ORDER BY role_key,source,group_key,permission_key,resource_key) AS paths
    FROM grants GROUP BY principal, artifact_key
), role_details AS (
    SELECT p.key, a.artifact_key, a.display_name AS title, a.active,
           rp.permission_key, rp.resource_key
    FROM page p JOIN public.security_role_permissions rp ON rp.role_key = p.key
    JOIN artifacts a ON rp.resource_key IN ('*','artifact:*:*','artifact:' || %(client)s || ':*',
                                           'artifact:' || %(client)s || ':' || a.artifact_key)
    WHERE %(perspective)s = 'roles'
), artifact_roles AS (
    SELECT a.key, r.role_key, r.role_name,
           jsonb_agg(jsonb_build_object('permission',rp.permission_key,'resource',rp.resource_key)
                     ORDER BY rp.permission_key,rp.resource_key) AS grants
    FROM page a JOIN public.security_role_permissions rp
      ON rp.resource_key IN ('*','artifact:*:*','artifact:' || %(client)s || ':*',
                             'artifact:' || %(client)s || ':' || a.key)
    JOIN visible_roles v USING(role_key) JOIN public.security_roles r USING(role_key)
    WHERE %(perspective)s = 'artifacts'
    GROUP BY a.key,r.role_key,r.role_name
), links AS (
    SELECT CASE WHEN %(perspective)s = 'users' THEN u.principal ELSE a.artifact_key END AS subject,
           CASE WHEN %(perspective)s = 'users' THEN a.display_name ELSE u.display_name END AS label,
           CASE WHEN %(perspective)s = 'users' THEN a.artifact_key ELSE u.principal END AS link_key,
           jsonb_build_object('artifact_key',a.artifact_key,'artifact_name',a.display_name,
               'display_name',u.display_name,'username',u.email,'active',u.active,'artifact_active',a.active,
               'assigned_view',d.assigned_view,'assigned_run',d.assigned_run,
               'can_view',u.active AND a.active AND d.assigned_view,'can_run',u.active AND a.active AND d.assigned_run,
               'details',d.paths[1:200],'details_truncated',cardinality(d.paths)>200) AS detail
    FROM user_artifact_details d JOIN people u USING (principal) JOIN artifacts a USING (artifact_key)
    UNION ALL
    SELECT key, title, artifact_key,
           jsonb_build_object('kind','artifact','name',title,'active',active,'key',artifact_key,
               'grants',jsonb_agg(jsonb_build_object('permission',permission_key,'resource',resource_key)
                                  ORDER BY permission_key,resource_key))
    FROM role_details GROUP BY key,title,artifact_key,active
    UNION ALL
    SELECT r.group_key, r.role_name, 'role:' || r.role_key,
           jsonb_build_object('kind','role','name',r.role_name,'key',r.role_key)
    FROM (SELECT gr.*, sr.role_name FROM group_roles gr JOIN public.security_roles sr USING(role_key)) r
    JOIN page p ON p.key = r.group_key WHERE %(perspective)s = 'groups'
    UNION ALL
    SELECT m.group_key, m.display_name, 'member:' || m.principal,
           jsonb_build_object('kind','member','name',m.display_name,'username',m.email)
    FROM memberships m JOIN page p ON p.key = m.group_key
    WHERE %(perspective)s = 'groups'
), ranked AS (
    SELECT *,row_number() OVER (PARTITION BY subject ORDER BY lower(label),link_key) AS ordinal
    FROM links
), results AS (
    SELECT p.*,
        count(r.ordinal) AS matches_count,
        coalesce(jsonb_agg(r.detail ORDER BY r.ordinal) FILTER (WHERE r.ordinal <= 200),'[]'::jsonb) AS matches
    FROM page p LEFT JOIN ranked r ON r.subject = p.key GROUP BY p.key,p.name,p.login,p.active
)
SELECT jsonb_build_object('client_key',%(client)s::text,'as_of',now(),'perspective',%(perspective)s::text,
    'audience',%(audience)s::text,'offset',%(offset)s::integer,'limit',50,'total',t.n,'has_more',t.n>%(offset)s+50,
    'rows',coalesce((SELECT jsonb_agg(jsonb_build_object('display_name',name,'username',login,'key',key,
        'artifact_key',CASE WHEN %(perspective)s='artifacts' THEN key END,
        'artifact_name',CASE WHEN %(perspective)s='artifacts' THEN name END,'active',active,
        'granting_roles',coalesce((SELECT jsonb_agg(jsonb_build_object('key',ar.role_key,'name',ar.role_name,'grants',ar.grants)
          ORDER BY lower(ar.role_name),ar.role_key) FROM artifact_roles ar WHERE ar.key=results.key),'[]'::jsonb),
        'total_matches',matches_count,'matches_truncated',matches_count>200,'matches',matches)
        ORDER BY lower(name),key) FROM results),'[]'::jsonb))
FROM (SELECT count(*) AS n FROM filtered) t
