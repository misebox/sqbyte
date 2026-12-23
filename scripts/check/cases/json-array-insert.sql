-- json_array_insert のパスの最後が配列の要素でないとき。キーを作る段まで進めばエラー、その前に止まれば元のまま
SELECT json_array_insert('[3]', '$[1][1].A1', 1);
SELECT json_array_insert('[]', '$[0][1].', 1), json_array_insert('{}', '$.c[2]', 1), json_array_insert('{}', '$.c[1].d]', 1);
SELECT json_array_insert('{}', '$.c[2].x', 1);
SELECT json_array_insert('{}', '$.c.d.', 1);
SELECT json_array_insert('{}', '$.c.d]', 1);
SELECT json_array_insert('[3]', '$[0].A1', 1), json_array_insert('[1]', '$.x', 2), json_array_insert('[1]', '$[#-1].a', 2);
SELECT json_array_insert('{"a":[1]}', '$.a[0].b', 1);
SELECT json_array_insert('[3]', '$[1][1].A1', 1, '$[0]', 9);
SELECT json_array_insert('[3]', '$[1].A1', 1);
SELECT json_array_insert('{}', '$.a.b', 1);
SELECT json_array_insert('[1]', '$[#].a', 2);
SELECT json_array_insert('{"a":[1]}', '$.a', 1);
SELECT json_array_insert('[{"a":1}]', '$[0].a', 2);
SELECT json_array_insert('[1]', '$', 2);
SELECT json_array_insert('{}', '$.a]', 1);
SELECT json_array_insert('[3]', '$[1]', 1), json_array_insert('[3]', '$[1][0]', 1), json_array_insert('[3]', '$[1][1]', 1), json_array_insert('{"a":{}}', '$.a.b[0]', 1);
