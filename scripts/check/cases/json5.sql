-- JSON5 の入力。改行を含むコメントと行の継続は fuzz_json.py では作れない
SELECT json('{a:1, // コメント
 b:2 /* 複数
 行 */, }');
SELECT json('[1, // 終わりのないコメント');
SELECT json('[1] // 最後のコメント');
SELECT json('[1 /* 閉じない');
SELECT json('/*/ 1'), 1;
SELECT json('//' || char(0x2028) || '[1]'), json('//' || char(13) || '[2]');
SELECT json('"ab\' || char(10) || 'c"'), json('"ab\' || char(13, 10) || 'c"'), json('"ab\' || char(13) || 'c"'), json('"ab\' || char(0x2029) || '"');
SELECT hex('"ab\' || char(10) || '"' ->> '$'), hex('"\0\v\x41"' ->> '$');
SELECT json('"\01"');
SELECT json('"\q"');
SELECT json('{\u0061b:1}'), '{\u0061b:1}' ->> 'ab';
SELECT '{"abc":123}' ->> 'a\x62c', '{"\u00e9":1}' -> '$."\xe9"', '{"\u000b\u0000":2}' -> '$."\v\0"';
SELECT json('{true:1, null:2, Infinity:3, t:4}');
SELECT json('{é:1, $:2, _:3}');
SELECT json('{1a:1}');
SELECT json('{a' || char(0xa0) || ':1}');
SELECT json('[inf, INFINITY, nan, snan, +Infinity, -inf]');
SELECT json('[-nan]');
SELECT json('[True]');
SELECT json('[4., .5, -.5, +4.e1, .5e-2, +0, -0]');
SELECT json('[.]');
SELECT json('[.e1]');
SELECT json('[+01]');
SELECT json('[0x]');
SELECT json('[0x7fffffffffffffff, 0x8000000000000000, -0x8000000000000000, -0x8000000000000001]');
SELECT json('[,]');
SELECT json('{,}');
SELECT json('[1,,]');
SELECT value ->> '$' FROM json_each('[0x10, .5, ''a"b'',]');
SELECT key, type, fullkey FROM json_tree('{a:{b_c:[1,],},''d e'':NaN}');
SELECT json_set('{a:1,}', '$.b', 2), json_remove('[1,2,]', '$[1]'), json_patch('{a:1}', '{a:null,b:.5}'), json_pretty('{a:[1,]}');
SELECT json_valid('{a:1}'), json_valid('{a:1}', 1), json_valid('{a:1}', 2), json_valid('{a:1}', 4), json_valid('{a 1}', 2), json_valid('{"a":1}', 2);
CREATE TABLE t(j CHECK(json_valid(j, 2)));
INSERT INTO t VALUES('{a:1}'), ('[0x1]');
INSERT INTO t VALUES('{a}');
SELECT json_group_array(json(j)) FROM t;
