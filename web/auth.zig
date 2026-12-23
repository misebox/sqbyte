//! --host で待ち受けるときのログイン。パスワードを確かめてセッションを作り、失敗が続くアドレスを待たせる。
//! セッションはメモリーにだけ持ち、サーバーが止まると消える
const std = @import("std");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const cookie_name = "sqbyte_session";
/// 32 バイト (256 ビット) の乱数を 16 進で書いた長さ
pub const secret_length = 64;
pub const Secret = [secret_length]u8;
pub const min_password_length = 8;
pub const max_password_length = 1024;
/// この時間、要求がなければセッションを終える。開いている画面は変更の知らせを待ち続けるので、閉じるまで終わらない
pub const session_idle_ms = 60 * 60 * 1000;
const max_sessions = 64;
const max_tracked_addresses = 256;
/// 失敗するたびに待たせる時間を 1 秒から倍にし、この長さで止める
const first_lock_ms = 1000;
const max_lock_ms = 5 * 60 * 1000;

pub const Session = struct {
    id: Secret,
    /// 状態を変えない要求も含め、API の要求は x-sqbyte-token ヘッダーにこれを付ける
    csrf: Secret,
    last_used_ms: i64,
};

const Failures = struct {
    address: [16]u8,
    count: u32,
    locked_until_ms: i64,
};

pub const Access = enum { allowed, no_session, wrong_token };

pub const Login = struct {
    /// パスワードそのものは持たず、比べるときに長さで時間が変わらないようにハッシュを比べる
    password_digest: [Sha256.digest_length]u8,
    sessions: [max_sessions]?Session = @splat(null),
    failures: [max_tracked_addresses]?Failures = @splat(null),

    pub fn init(password: []const u8) Login {
        return .{ .password_digest = digest(password) };
    }

    pub fn passwordMatches(self: *const Login, given: []const u8) bool {
        return std.crypto.timing_safe.eql([Sha256.digest_length]u8, self.password_digest, digest(given));
    }

    /// 新しいセッションを作る。いっぱいなら最も長く使われていないものを捨てる
    pub fn createSession(self: *Login, io: Io, now_ms: i64) !Session {
        const session: Session = .{ .id = try makeSecret(io), .csrf = try makeSecret(io), .last_used_ms = now_ms };
        var slot = &self.sessions[0];
        for (&self.sessions) |*candidate| {
            const known = candidate.* orelse {
                slot = candidate;
                break;
            };
            if (known.last_used_ms < (slot.* orelse unreachable).last_used_ms) slot = candidate;
        }
        slot.* = session;
        return session;
    }

    /// Cookie のセッションが生きていれば、使った時刻を進めて返す
    pub fn findSession(self: *Login, id: []const u8, now_ms: i64) ?*Session {
        for (&self.sessions) |*slot| {
            const session = if (slot.*) |*known| known else continue;
            if (!secretsMatch(&session.id, id)) continue;
            if (now_ms - session.last_used_ms > session_idle_ms) {
                slot.* = null;
                return null;
            }
            session.last_used_ms = now_ms;
            return session;
        }
        return null;
    }

    pub fn endSession(self: *Login, id: []const u8) void {
        for (&self.sessions) |*slot| {
            const session = slot.* orelse continue;
            if (secretsMatch(&session.id, id)) slot.* = null;
        }
    }

    /// Cookie のセッションと、ヘッダーの CSRF トークンを確かめる
    pub fn check(self: *Login, cookie_header: ?[]const u8, token: ?[]const u8, now_ms: i64) Access {
        const id = cookieValue(cookie_header orelse "", cookie_name) orelse return .no_session;
        const session = self.findSession(id, now_ms) orelse return .no_session;
        return if (secretsMatch(&session.csrf, token orelse "")) .allowed else .wrong_token;
    }

    /// address がまだ待つ時間 (ミリ秒)。待たなくてよければ 0
    pub fn lockedFor(self: *Login, address: [16]u8, now_ms: i64) i64 {
        const known = self.findFailures(address) orelse return 0;
        return @max(0, known.locked_until_ms - now_ms);
    }

    /// 失敗を数え、次に試せるまで待たせる。続けて失敗した数を返す
    pub fn recordFailure(self: *Login, address: [16]u8, now_ms: i64) u32 {
        const known = self.findFailures(address) orelse self.freeFailures(address);
        known.count += 1;
        known.locked_until_ms = now_ms + @min(max_lock_ms, std.math.shl(i64, first_lock_ms, @min(known.count - 1, 20)));
        return known.count;
    }

    pub fn clearFailures(self: *Login, address: [16]u8) void {
        for (&self.failures) |*slot| {
            const known = slot.* orelse continue;
            if (std.mem.eql(u8, &known.address, &address)) slot.* = null;
        }
    }

    fn findFailures(self: *Login, address: [16]u8) ?*Failures {
        for (&self.failures) |*slot| {
            const known = if (slot.*) |*failures| failures else continue;
            if (std.mem.eql(u8, &known.address, &address)) return known;
        }
        return null;
    }

    /// address を数える場所。空きがなければ、待たせる時間が最も早く終わるものを捨てて使う
    fn freeFailures(self: *Login, address: [16]u8) *Failures {
        var chosen = &self.failures[0];
        for (&self.failures) |*slot| {
            const known = slot.* orelse {
                chosen = slot;
                break;
            };
            if (known.locked_until_ms < (chosen.* orelse unreachable).locked_until_ms) chosen = slot;
        }
        chosen.* = .{ .address = address, .count = 0, .locked_until_ms = 0 };
        return if (chosen.*) |*failures| failures else unreachable;
    }
};

fn digest(text: []const u8) [Sha256.digest_length]u8 {
    var out: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(text, &out, .{});
    return out;
}

/// 一致しない位置によって時間が変わらないように比べる
pub fn secretsMatch(expected: *const Secret, given: []const u8) bool {
    if (given.len != secret_length) return false;
    return std.crypto.timing_safe.eql(Secret, expected.*, given[0..secret_length].*);
}

pub fn makeSecret(io: Io) !Secret {
    var bytes: [secret_length / 2]u8 = undefined;
    try io.randomSecure(&bytes);
    var secret: Secret = undefined;
    _ = std.fmt.bufPrint(&secret, "{x}", .{&bytes}) catch unreachable;
    return secret;
}

/// Cookie ヘッダーから name の値を取り出す
pub fn cookieValue(header: []const u8, name: []const u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, header, ';');
    while (pairs.next()) |pair| {
        const trimmed = std.mem.trim(u8, pair, " \t");
        const equals = std.mem.findScalar(u8, trimmed, '=') orelse continue;
        if (std.mem.eql(u8, trimmed[0..equals], name)) return trimmed[equals + 1 ..];
    }
    return null;
}

/// 失敗を数えるときのアドレス。ポートは含めない。IPv4 は IPv6 の形 (::ffff:a.b.c.d) にそろえる
pub fn addressKey(address: Io.net.IpAddress) [16]u8 {
    return switch (address) {
        .ip4 => |ip4| [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff } ++ ip4.bytes,
        .ip6 => |ip6| ip6.bytes,
    };
}

/// POST などで、要求が同じオリジンのページから来たか。ヘッダーがなければ (curl など) 通す
pub fn isSameOrigin(origin: ?[]const u8, fetch_site: ?[]const u8, host: []const u8) bool {
    if (fetch_site) |site| if (!std.mem.eql(u8, site, "same-origin")) return false;
    const given = origin orelse return true;
    inline for (.{ "http://", "https://" }) |scheme| {
        if (std.mem.startsWith(u8, given, scheme) and std.ascii.eqlIgnoreCase(given[scheme.len..], host)) return true;
    }
    return false;
}

const testing = std.testing;

test "パスワードは全体が一致したときだけ通す" {
    const login: Login = .init("correct horse");
    try testing.expect(login.passwordMatches("correct horse"));
    try testing.expect(!login.passwordMatches("correct hors"));
    try testing.expect(!login.passwordMatches("correct horse "));
    try testing.expect(!login.passwordMatches(""));
}

test "秘密の値は長さと全ての文字が一致したときだけ通す" {
    const secret = try makeSecret(testing.io);
    try testing.expect(secretsMatch(&secret, &secret));
    try testing.expect(!secretsMatch(&secret, secret[0 .. secret_length - 1]));
    try testing.expect(!secretsMatch(&secret, ""));
    var other = secret;
    other[0] +%= 1;
    try testing.expect(!secretsMatch(&secret, &other));
    try testing.expect(!std.mem.eql(u8, &secret, &(try makeSecret(testing.io))));
}

test "Cookie から名前の値を取り出す" {
    try testing.expectEqualStrings("abc", cookieValue("sqbyte_session=abc", cookie_name).?);
    try testing.expectEqualStrings("abc", cookieValue("theme=dark; sqbyte_session=abc; x=1", cookie_name).?);
    try testing.expectEqualStrings("", cookieValue("sqbyte_session=", cookie_name).?);
    try testing.expectEqual(null, cookieValue("xsqbyte_session=abc", cookie_name));
    try testing.expectEqual(null, cookieValue("", cookie_name));
}

test "セッションは使うたびに延び、使わない時間が続くと終わる" {
    var login: Login = .init("password");
    const session = try login.createSession(testing.io, 0);
    try testing.expect(login.findSession(&session.id, session_idle_ms) != null);
    try testing.expect(login.findSession(&session.id, 2 * session_idle_ms) != null);
    try testing.expectEqual(null, login.findSession(&session.id, 3 * session_idle_ms + 1));
    try testing.expectEqual(null, login.findSession(&session.id, 3 * session_idle_ms + 1));
}

test "ログアウトしたセッションは通さない" {
    var login: Login = .init("password");
    const session = try login.createSession(testing.io, 0);
    const other = try login.createSession(testing.io, 0);
    login.endSession(&session.id);
    try testing.expectEqual(null, login.findSession(&session.id, 1));
    try testing.expect(login.findSession(&other.id, 1) != null);
}

test "セッションがいっぱいなら、最も長く使われていないものを捨てる" {
    var login: Login = .init("password");
    var ids: [max_sessions]Secret = undefined;
    for (&ids, 0..) |*id, i| id.* = (try login.createSession(testing.io, @intCast(i))).id;
    _ = login.findSession(&ids[0], max_sessions);
    _ = try login.createSession(testing.io, max_sessions + 1);
    try testing.expect(login.findSession(&ids[0], max_sessions + 2) != null);
    try testing.expectEqual(null, login.findSession(&ids[1], max_sessions + 2));
    try testing.expect(login.findSession(&ids[2], max_sessions + 2) != null);
}

test "API は Cookie のセッションと、そのセッションの CSRF トークンがそろったときだけ通す" {
    var login: Login = .init("password");
    const session = try login.createSession(testing.io, 0);
    var cookie_buffer: [128]u8 = undefined;
    const cookie = try std.fmt.bufPrint(&cookie_buffer, "{s}={s}", .{ cookie_name, &session.id });
    try testing.expectEqual(.allowed, login.check(cookie, &session.csrf, 1));
    try testing.expectEqual(.wrong_token, login.check(cookie, null, 1));
    try testing.expectEqual(.wrong_token, login.check(cookie, &session.id, 1));
    try testing.expectEqual(.no_session, login.check(null, &session.csrf, 1));
    try testing.expectEqual(.no_session, login.check("sqbyte_session=nope", &session.csrf, 1));
}

test "失敗するたびに待つ時間が倍になり、上限で止まる。成功すれば戻る" {
    var login: Login = .init("password");
    const address = addressKey(try Io.net.IpAddress.parse("192.0.2.1", 0));
    const other = addressKey(try Io.net.IpAddress.parse("192.0.2.2", 0));
    try testing.expectEqual(0, login.lockedFor(address, 0));
    try testing.expectEqual(1, login.recordFailure(address, 0));
    try testing.expectEqual(1000, login.lockedFor(address, 0));
    try testing.expectEqual(0, login.lockedFor(address, 1000));
    try testing.expectEqual(0, login.lockedFor(other, 0));
    try testing.expectEqual(2, login.recordFailure(address, 1000));
    try testing.expectEqual(2000, login.lockedFor(address, 1000));
    for (0..30) |_| _ = login.recordFailure(address, 0);
    try testing.expectEqual(max_lock_ms, login.lockedFor(address, 0));
    login.clearFailures(address);
    try testing.expectEqual(0, login.lockedFor(address, 0));
}

test "失敗を数えるアドレスがいっぱいなら、待つ時間が最も早く終わるものを捨てる" {
    var login: Login = .init("password");
    for (0..max_tracked_addresses) |i| {
        var key: [16]u8 = @splat(0);
        key[0] = @intCast(i);
        _ = login.recordFailure(key, @intCast(i));
    }
    const first: [16]u8 = @splat(0);
    const newcomer = addressKey(try Io.net.IpAddress.parse("192.0.2.9", 0));
    try testing.expectEqual(1, login.recordFailure(newcomer, 1000));
    try testing.expectEqual(0, login.lockedFor(first, 0));
    try testing.expectEqual(1000, login.lockedFor(newcomer, 1000));
}

test "POST は同じオリジンから来たものだけ通す" {
    try testing.expect(isSameOrigin(null, null, "192.0.2.1:8080"));
    try testing.expect(isSameOrigin("http://192.0.2.1:8080", "same-origin", "192.0.2.1:8080"));
    try testing.expect(isSameOrigin("https://db.example:8080", null, "db.example:8080"));
    try testing.expect(!isSameOrigin("http://evil.example", null, "192.0.2.1:8080"));
    try testing.expect(!isSameOrigin("null", null, "192.0.2.1:8080"));
    try testing.expect(!isSameOrigin(null, "cross-site", "192.0.2.1:8080"));
    try testing.expect(!isSameOrigin(null, "same-site", "192.0.2.1:8080"));
    try testing.expect(!isSameOrigin("http://192.0.2.1:8080", "none", "192.0.2.1:8080"));
}
