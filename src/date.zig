const std = @import("std");
const os = @import("os.zig");
const value_module = @import("value.zig");
const Environment = @import("functions.zig").Environment;
const Error = os.Error;
const Value = value_module.Value;

const ms_per_day = 86_400_000;
/// ユリウス日 0 から 1970-01-01 までのミリ秒
const unix_epoch_ms = 210_866_760_000_000;
/// 9999-12-31 23:59:59.999
const max_julian_ms = 464_269_060_799_999;

const Civil = struct { year: i64, month: i64, day: i64 };

fn civilToDays(year: i64, month: i64, day: i64) i64 {
    const shifted_year = if (month <= 2) year - 1 else year;
    const era = @divFloor(shifted_year, 400);
    const year_of_era = shifted_year - era * 400;
    const month_from_march = @mod(month + 9, 12);
    const day_of_year = @divTrunc(153 * month_from_march + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divTrunc(year_of_era, 4) - @divTrunc(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

fn daysToCivil(days: i64) Civil {
    const shifted = days + 719468;
    const era = @divFloor(shifted, 146097);
    const day_of_era = shifted - era * 146097;
    const year_of_era = @divTrunc(day_of_era - @divTrunc(day_of_era, 1460) + @divTrunc(day_of_era, 36524) - @divTrunc(day_of_era, 146096), 365);
    const day_of_year = day_of_era - (365 * year_of_era + @divTrunc(year_of_era, 4) - @divTrunc(year_of_era, 100));
    const month_from_march = @divTrunc(5 * day_of_year + 2, 153);
    const month = if (month_from_march < 10) month_from_march + 3 else month_from_march - 9;
    return .{
        .year = year_of_era + era * 400 + @intFromBool(month <= 2),
        .month = month,
        .day = day_of_year - @divTrunc(153 * month_from_march + 2, 5) + 1,
    };
}

/// ユリウス日 0 からのミリ秒で表した時刻
const Moment = struct {
    ms: i64,
    has_subsecond: bool = false,

    fn unixMs(self: Moment) i64 {
        return self.ms - unix_epoch_ms;
    }

    fn days(self: Moment) i64 {
        return @divFloor(self.unixMs(), ms_per_day);
    }

    fn msOfDay(self: Moment) i64 {
        return @mod(self.unixMs(), ms_per_day);
    }

    fn civil(self: Moment) Civil {
        return daysToCivil(self.days());
    }

    fn fromCivil(year: i64, month: i64, day: i64, ms_of_day: i64) Moment {
        // 月が範囲を越えていれば年へ繰り越す
        const months = year * 12 + month - 1;
        const days_from_epoch = civilToDays(@divFloor(months, 12), @mod(months, 12) + 1, day);
        return .{ .ms = days_from_epoch * ms_per_day + ms_of_day + unix_epoch_ms };
    }

    fn weekday(self: Moment) i64 {
        return @mod(self.days() + 4, 7);
    }

    fn dayOfYear(self: Moment) i64 {
        return self.days() - civilToDays(self.civil().year, 1, 1);
    }
};

fn digitsAt(text: []const u8, start: usize, count: usize) ?i64 {
    if (start + count > text.len) return null;
    var result: i64 = 0;
    for (text[start..][0..count]) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
        result = result * 10 + (byte - '0');
    }
    return result;
}

fn charAt(text: []const u8, index: usize) u8 {
    return if (index < text.len) text[index] else 0;
}

/// HH:MM[:SS[.SSS]][Z|±HH:MM] をその日のミリ秒に変換する
fn parseClock(text: []const u8) ?i64 {
    const hour = digitsAt(text, 0, 2) orelse return null;
    if (charAt(text, 2) != ':') return null;
    const minute = digitsAt(text, 3, 2) orelse return null;
    if (hour > 24 or minute > 59) return null;
    var ms = (hour * 60 + minute) * 60_000;
    var i: usize = 5;
    if (charAt(text, i) == ':') {
        const second = digitsAt(text, 6, 2) orelse return null;
        if (second > 59) return null;
        ms += second * 1000;
        i = 8;
        if (charAt(text, i) == '.' and std.ascii.isDigit(charAt(text, i + 1))) {
            var scale: f64 = 1000;
            var fraction: f64 = 0;
            i += 1;
            while (std.ascii.isDigit(charAt(text, i))) : (i += 1) {
                scale /= 10;
                fraction += scale * @as(f64, @floatFromInt(text[i] - '0'));
            }
            ms += @intFromFloat(fraction + 0.5);
        }
    }
    const rest = std.mem.trim(u8, text[i..], " ");
    if (rest.len == 0 or std.ascii.eqlIgnoreCase(rest, "z")) return ms;
    const direction: i64 = switch (rest[0]) {
        '+' => 1,
        '-' => -1,
        else => return null,
    };
    const zone_hour = digitsAt(rest, 1, 2) orelse return null;
    const zone_minute = digitsAt(rest, 4, 2) orelse return null;
    if (rest.len != 6 or rest[3] != ':' or zone_hour > 14 or zone_minute > 59) return null;
    return ms - direction * (zone_hour * 60 + zone_minute) * 60_000;
}

fn parseMoment(text: []const u8) ?Moment {
    if (digitsAt(text, 0, 4)) |year| if (charAt(text, 4) == '-') {
        const month = digitsAt(text, 5, 2) orelse return null;
        const day = digitsAt(text, 8, 2) orelse return null;
        if (charAt(text, 7) != '-' or month < 1 or month > 12 or day < 1 or day > 31) return null;
        const rest = std.mem.trimStart(u8, text[10..], " T");
        const clock = if (rest.len == 0) 0 else parseClock(rest) orelse return null;
        return .fromCivil(year, month, day, clock);
    };
    if (parseClock(text)) |clock| return .fromCivil(2000, 1, 1, clock);
    const parsed = value_module.parseNumberPrefix(text);
    return if (parsed.is_complete) fromJulian(value_module.toReal(parsed.value)) else null;
}

fn fromJulian(days: f64) ?Moment {
    if (days < 0 or days >= 5373484.5) return null;
    return .{ .ms = @intFromFloat(days * ms_per_day + 0.5) };
}

fn applyModifier(moment: *Moment, modifier: []const u8, raw_number: ?f64) bool {
    var buffer: [40]u8 = undefined;
    if (modifier.len > buffer.len) return false;
    const text = std.ascii.lowerString(&buffer, modifier);
    const eql = std.mem.eql;
    // ユリウス日として読めない数値は、UNIX 時刻とみなす
    const is_automatic = eql(u8, text, "auto");
    if (is_automatic and moment.ms >= 0) return true;
    if (eql(u8, text, "julianday")) return raw_number != null and moment.ms >= 0;
    if (eql(u8, text, "localtime")) {
        moment.ms += os.localOffsetMs(moment.unixMs());
        return true;
    }
    if (eql(u8, text, "utc")) {
        const guess = moment.unixMs() - os.localOffsetMs(moment.unixMs());
        moment.ms -= os.localOffsetMs(guess);
        return true;
    }
    if (eql(u8, text, "subsec") or eql(u8, text, "subsecond")) {
        moment.has_subsecond = true;
        return true;
    }
    if (is_automatic or eql(u8, text, "unixepoch")) {
        const seconds = raw_number orelse return false;
        if (@abs(seconds) > 300_000_000_000) return false;
        moment.ms = @as(i64, @intFromFloat(@round(seconds * 1000))) + unix_epoch_ms;
        return true;
    }
    if (std.mem.startsWith(u8, text, "start of ")) {
        const civil = moment.civil();
        const unit = text["start of ".len..];
        if (eql(u8, unit, "day")) moment.* = .fromCivil(civil.year, civil.month, civil.day, 0) else if (eql(u8, unit, "month")) moment.* = .fromCivil(civil.year, civil.month, 1, 0) else if (eql(u8, unit, "year")) moment.* = .fromCivil(civil.year, 1, 1, 0) else return false;
        return true;
    }
    if (std.mem.startsWith(u8, text, "weekday ")) {
        const wanted = std.fmt.parseInt(i64, std.mem.trim(u8, text["weekday ".len..], " "), 10) catch return false;
        if (wanted < 0 or wanted > 6) return false;
        moment.ms += @mod(wanted - moment.weekday(), 7) * ms_per_day;
        return true;
    }
    return applyOffset(moment, text);
}

fn applyOffset(moment: *Moment, text: []const u8) bool {
    const space = std.mem.findScalar(u8, text, ' ') orelse {
        const is_signed = text.len > 0 and (text[0] == '+' or text[0] == '-');
        const clock = parseClock(if (is_signed) text[1..] else text) orelse return false;
        moment.ms += if (text[0] == '-') -clock else clock;
        return true;
    };
    const parsed = value_module.parseNumberPrefix(text[0..space]);
    if (!parsed.is_complete) return false;
    const amount = value_module.toReal(parsed.value);
    if (@abs(amount) > 1e12) return false;
    const unit = std.mem.trimEnd(u8, std.mem.trim(u8, text[space..], " "), "s");
    const is_month = std.mem.eql(u8, unit, "month");
    if (is_month or std.mem.eql(u8, unit, "year")) {
        const whole: i64 = @intFromFloat(amount);
        if (@abs(whole) > 200_000) return false;
        const civil = moment.civil();
        const fraction_days = (amount - @trunc(amount)) * @as(f64, if (is_month) 30 else 365);
        moment.* = .fromCivil(civil.year + if (is_month) 0 else whole, civil.month + if (is_month) whole else 0, civil.day, moment.msOfDay());
        moment.ms += @intFromFloat(fraction_days * ms_per_day);
        return true;
    }
    const units = [_]struct { []const u8, f64 }{ .{ "day", ms_per_day }, .{ "hour", 3_600_000 }, .{ "minute", 60_000 }, .{ "second", 1000 } };
    for (units) |entry| {
        if (!std.mem.eql(u8, unit, entry[0])) continue;
        moment.ms += @intFromFloat(@round(amount * entry[1]));
        return true;
    }
    return false;
}

/// 現在時刻とタイムゾーンは、インデックス・生成列・CHECK の式では使えない
fn failIfDeterministic(env: Environment) Error!void {
    if (env.ctx.deterministic_in) |place| return env.ctx.fail("non-deterministic use of {s}() in {s}", .{ env.name, place });
}

fn currentMoment(env: Environment) Error!Moment {
    try failIfDeterministic(env);
    return .{ .ms = os.nowMs() + unix_epoch_ms };
}

fn momentOf(env: Environment, args: []const Value) Error!?Moment {
    if (args.len == 0) return try currentMoment(env);
    var raw_number: ?f64 = null;
    var moment: Moment = switch (args[0]) {
        .null => return null,
        .int, .real => number: {
            raw_number = value_module.toReal(args[0]);
            break :number fromJulian(raw_number.?) orelse .{ .ms = -1 };
        },
        .text, .blob => |text| text: {
            if (std.ascii.eqlIgnoreCase(text, "now")) break :text try currentMoment(env);
            const parsed = value_module.parseNumberPrefix(text);
            if (parsed.is_complete) raw_number = value_module.toReal(parsed.value);
            break :text parseMoment(text) orelse if (raw_number != null) .{ .ms = -1 } else return null;
        },
    };
    for (args[1..], 0..) |arg, i| {
        if (arg == .null) return null;
        const modifier = try value_module.toText(arg, env.ctx.arena());
        if (std.ascii.eqlIgnoreCase(modifier, "localtime") or std.ascii.eqlIgnoreCase(modifier, "utc")) try failIfDeterministic(env);
        if (!applyModifier(&moment, modifier, if (i == 0) raw_number else null)) return null;
    }
    return if (moment.ms < 0 or moment.ms > max_julian_ms) null else moment;
}

fn render(env: Environment, template: []const u8, args: []const Value) Error!Value {
    const moment = try momentOf(env, args) orelse return .null;
    const arena = env.ctx.arena();
    const civil = moment.civil();
    const ms_of_day = moment.msOfDay();
    const hour = @divTrunc(ms_of_day, 3_600_000);
    const hour12 = if (@mod(hour, 12) == 0) 12 else @mod(hour, 12);
    const minute = @mod(@divTrunc(ms_of_day, 60_000), 60);
    const second = @mod(@divTrunc(ms_of_day, 1000), 60);
    var text: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < template.len) : (i += 1) {
        if (template[i] != '%') {
            try text.append(arena, template[i]);
            continue;
        }
        i += 1;
        const monday_based = @mod(moment.weekday() + 6, 7);
        switch (charAt(template, i)) {
            'Y' => try number(arena, &text, civil.year, 4, '0'),
            'm' => try number(arena, &text, civil.month, 2, '0'),
            'd' => try number(arena, &text, civil.day, 2, '0'),
            'e' => try number(arena, &text, civil.day, 2, ' '),
            'H' => try number(arena, &text, hour, 2, '0'),
            'k' => try number(arena, &text, hour, 2, ' '),
            'I' => try number(arena, &text, hour12, 2, '0'),
            'l' => try number(arena, &text, hour12, 2, ' '),
            'M' => try number(arena, &text, minute, 2, '0'),
            'S' => try number(arena, &text, second, 2, '0'),
            'f' => {
                try number(arena, &text, second, 2, '0');
                try text.append(arena, '.');
                try number(arena, &text, @mod(ms_of_day, 1000), 3, '0');
            },
            'F' => try text.appendSlice(arena, (try render(env, "%Y-%m-%d", args)).text),
            'T' => try text.appendSlice(arena, (try render(env, "%H:%M:%S", args)).text),
            'R' => try text.appendSlice(arena, (try render(env, "%H:%M", args)).text),
            'j' => try number(arena, &text, moment.dayOfYear() + 1, 3, '0'),
            'w' => try number(arena, &text, moment.weekday(), 1, '0'),
            'u' => try number(arena, &text, monday_based + 1, 1, '0'),
            'U' => try number(arena, &text, @divTrunc(moment.dayOfYear() - moment.weekday() + 7, 7), 2, '0'),
            'W' => try number(arena, &text, @divTrunc(moment.dayOfYear() - monday_based + 7, 7), 2, '0'),
            'p' => try text.appendSlice(arena, if (hour >= 12) "PM" else "AM"),
            'P' => try text.appendSlice(arena, if (hour >= 12) "pm" else "am"),
            's' => try number(arena, &text, @divFloor(moment.unixMs(), 1000), 1, '0'),
            'J' => try text.appendSlice(arena, try value_module.toText(julianValue(moment), arena)),
            '%' => try text.append(arena, '%'),
            else => return .null,
        }
    }
    return .{ .text = text.items };
}

fn number(arena: std.mem.Allocator, text: *std.ArrayList(u8), value: i64, width: usize, fill: u8) Error!void {
    var buffer: [40]u8 = undefined;
    const digits = value_module.formatInt(&buffer, value);
    try text.appendNTimes(arena, fill, width -| digits.len);
    try text.appendSlice(arena, digits);
}

fn julianValue(moment: Moment) Value {
    return .{ .real = @as(f64, @floatFromInt(moment.ms)) / ms_per_day };
}

fn wantsSubsecond(args: []const Value) bool {
    for (args) |arg| {
        if (arg == .text and (std.ascii.eqlIgnoreCase(arg.text, "subsec") or std.ascii.eqlIgnoreCase(arg.text, "subsecond"))) return true;
    }
    return false;
}

pub fn date(env: Environment, args: []const Value) Error!Value {
    return render(env, "%Y-%m-%d", args);
}

pub fn time(env: Environment, args: []const Value) Error!Value {
    return render(env, if (wantsSubsecond(args)) "%H:%M:%f" else "%H:%M:%S", args);
}

pub fn datetime(env: Environment, args: []const Value) Error!Value {
    return render(env, if (wantsSubsecond(args)) "%Y-%m-%d %H:%M:%f" else "%Y-%m-%d %H:%M:%S", args);
}

pub fn strftime(env: Environment, args: []const Value) Error!Value {
    if (args[0] == .null) return .null;
    return render(env, try value_module.toText(args[0], env.ctx.arena()), args[1..]);
}

pub fn julianday(env: Environment, args: []const Value) Error!Value {
    return julianValue(try momentOf(env, args) orelse return .null);
}

pub fn unixepoch(env: Environment, args: []const Value) Error!Value {
    const moment = try momentOf(env, args) orelse return .null;
    if (moment.has_subsecond) return .{ .real = @as(f64, @floatFromInt(moment.unixMs())) / 1000 };
    return .{ .int = @divFloor(moment.unixMs(), 1000) };
}

test "暦日と通算日の変換" {
    try std.testing.expectEqual(0, civilToDays(1970, 1, 1));
    try std.testing.expectEqual(11016, civilToDays(2000, 2, 29));
    var days: i64 = -800_000;
    while (days < 800_000) : (days += 997) {
        const civil = daysToCivil(days);
        try std.testing.expectEqual(days, civilToDays(civil.year, civil.month, civil.day));
    }
}
