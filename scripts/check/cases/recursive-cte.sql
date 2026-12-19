WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<200000) SELECT count(*), sum(n) FROM c;
WITH RECURSIVE c(n, s) AS (SELECT 1, 'a' UNION ALL SELECT n+1, s || char(97 + n % 26) FROM c WHERE n<300) SELECT count(*), sum(length(s)), max(s) FROM c;
WITH RECURSIVE c(n) AS (SELECT 1 UNION SELECT n % 5000 + 1 FROM c) SELECT count(*), sum(n) FROM c;
WITH RECURSIVE tree(id, depth) AS (SELECT 1, 0 UNION ALL SELECT id * 2 + k, depth + 1 FROM tree, (SELECT 0 AS k UNION ALL SELECT 1) WHERE depth < 14) SELECT count(*), sum(id), max(depth) FROM tree;
WITH RECURSIVE tree(id, depth) AS (SELECT 1, 0 UNION ALL SELECT id * 2 + k, depth + 1 FROM tree, (SELECT 0 AS k UNION ALL SELECT 1) WHERE depth < 9 ORDER BY 2 DESC) SELECT group_concat(id) FROM (SELECT id FROM tree LIMIT 40);
WITH RECURSIVE tree(id, depth) AS (SELECT 1, 0 UNION ALL SELECT id * 2 + k, depth + 1 FROM tree, (SELECT 0 AS k UNION ALL SELECT 1) WHERE depth < 9 ORDER BY 1) SELECT group_concat(id) FROM (SELECT id FROM tree LIMIT 40 OFFSET 500);
WITH RECURSIVE c(n, t) AS (SELECT 1, 'x' UNION ALL SELECT n+1, 'text' || n FROM c WHERE n<5000) SELECT a.n, a.t, b.t FROM c a JOIN c b ON b.n = a.n + 1 WHERE a.n % 1000 = 0;
WITH RECURSIVE c(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM c LIMIT 100000) SELECT count(*), sum(n) FROM c;
WITH RECURSIVE fib(a, b) AS (SELECT 0, 1 UNION ALL SELECT b, a + b FROM fib WHERE b < 1000000000000) SELECT count(*), max(a) FROM fib;
