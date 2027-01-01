//! The JavaScript rules for numbers, dates and text that the snapshot's values depend
//! on. Providers send numbers as text, leave fields out or send null, and a reading has
//! to come out as it always did, so each rule is stated once, here.

use chrono::{Local, NaiveDate, NaiveDateTime, NaiveTime, TimeDelta, TimeZone, Utc};
use serde_json::{Map, Value};

/// A property that counts as present: JavaScript treats null, false, 0 and "" as absent
/// wherever the bridge writes `value?.name || fallback`.
pub fn truthy(value: &Value) -> bool {
    match value {
        Value::Null => false,
        Value::Bool(flag) => *flag,
        Value::Number(number) => number.as_f64().is_some_and(|number| number != 0.0),
        Value::String(text) => !text.is_empty(),
        Value::Array(_) | Value::Object(_) => true,
    }
}

/// The named property if it is truthy.
pub fn property<'a>(object: &'a Map<String, Value>, name: &str) -> Option<&'a Value> {
    object.get(name).filter(|value| truthy(value))
}

/// A value that is a number already.
pub fn number(value: Option<&Value>) -> Option<f64> {
    value.and_then(Value::as_f64)
}

/// `Number(value)`, with `None` for NaN and the infinities.
pub fn to_finite(value: Option<&Value>) -> Option<f64> {
    let number = match value? {
        Value::Null => 0.0,
        Value::Bool(flag) => f64::from(u8::from(*flag)),
        Value::Number(number) => number.as_f64()?,
        Value::String(text) => parse_number(text)?,
        Value::Array(items) => match items.as_slice() {
            [] => 0.0,
            [Value::Null] => 0.0,
            [item @ (Value::Number(_) | Value::String(_) | Value::Array(_))] => to_finite(Some(item))?,
            _ => return None,
        },
        Value::Object(_) => return None,
    };
    number.is_finite().then_some(number)
}

/// `Number(text)`: the whole text has to be a number, and no text at all is 0.
pub fn parse_number(text: &str) -> Option<f64> {
    let text = text.trim();
    if text.is_empty() {
        return Some(0.0);
    }
    for (prefix, radix) in [("0x", 16), ("0o", 8), ("0b", 2)] {
        if text.len() > 2 && text.is_char_boundary(2) && text[..2].eq_ignore_ascii_case(prefix) {
            let digits = &text[2..];
            return digits.chars().try_fold(0.0, |sum, digit| digit.to_digit(radix).map(|digit| sum * f64::from(radix) + f64::from(digit)));
        }
    }
    // Rust also reads "inf" and "nan" in any case.
    if !text.bytes().all(|byte| byte.is_ascii_digit() || b"+-.eE".contains(&byte)) {
        return None;
    }
    text.parse().ok().filter(|number: &f64| number.is_finite())
}

/// `Number.parseInt(text, 10)`: as many digits as the text starts with.
pub fn parse_int(text: &str) -> Option<f64> {
    let text = text.trim_start();
    let unsigned = text.strip_prefix(['+', '-']).unwrap_or(text);
    let digits = unsigned.bytes().take_while(u8::is_ascii_digit).count();
    let number: f64 = unsigned[..digits].parse().ok()?;
    number.is_finite().then_some(if text.starts_with('-') { -number } else { number })
}

/// `Number.parseFloat(text)`: as much of a number as the text starts with.
pub fn parse_float(text: &str) -> Option<f64> {
    let text = text.trim_start();
    let bytes = text.as_bytes();
    let digits = |from: usize| bytes[from..].iter().take_while(|byte| byte.is_ascii_digit()).count();
    let sign = usize::from(matches!(bytes.first(), Some(b'+' | b'-')));
    let whole = digits(sign);
    let mut end = sign + whole;
    if bytes.get(end) == Some(&b'.') {
        let fraction = digits(end + 1);
        if whole + fraction == 0 {
            return None;
        }
        end += 1 + fraction;
    } else if whole == 0 {
        return None;
    }
    if matches!(bytes.get(end), Some(b'e' | b'E')) {
        let sign = usize::from(matches!(bytes.get(end + 1), Some(b'+' | b'-')));
        let exponent = digits(end + 1 + sign);
        if exponent > 0 {
            end += 1 + sign + exponent;
        }
    }
    text[..end].parse().ok().filter(|number: &f64| number.is_finite())
}

/// `Math.round`: halves go up, also below zero.
pub fn round(number: f64) -> f64 {
    let floor = number.floor();
    if number - floor >= 0.5 { floor + 1.0 } else { floor }
}

/// A share of a limit as whole percent, within 0 and 100.
pub fn percent(number: f64) -> Value {
    json_number(round(number).clamp(0.0, 100.0))
}

/// A number as JSON writes it: whole numbers without a fraction. Not finite is null.
pub fn json_number(number: f64) -> Value {
    const EXACT: f64 = 9_007_199_254_740_992.0;
    if number.fract() == 0.0 && number.abs() < EXACT {
        // Exact below 2^53, and -0 becomes 0 as in JSON.stringify.
        #[allow(clippy::cast_possible_truncation)]
        return Value::from(number as i64);
    }
    Value::from(number)
}

/// `Date.parse` for ISO 8601, in milliseconds since 1970. A date alone is UTC and a time
/// without an offset is local, as JavaScript has it. Other formats, which JavaScript
/// reads in ways each engine chooses, are no date here: no provider sends one.
pub fn parse_date(text: &str) -> Option<i64> {
    let field = |from: usize, length: usize| -> Option<u32> {
        let digits = text.get(from..from + length)?;
        digits.bytes().all(|byte| byte.is_ascii_digit()).then(|| digits.parse().ok())?
    };
    let year = i32::try_from(field(0, 4)?).ok()?;
    let mut end = 4;
    let mut date = [1, 1];
    for part in &mut date {
        if text.as_bytes().get(end) != Some(&b'-') {
            break;
        }
        *part = field(end + 1, 2)?;
        end += 3;
    }
    let day = NaiveDate::from_ymd_opt(year, date[0], 1)?;
    // Like V8: any day up to 31 is taken and runs over into the next month.
    let day = (1..=31).contains(&date[1]).then(|| day + TimeDelta::days(i64::from(date[1]) - 1))?;
    if end == text.len() {
        return Some(day.and_time(NaiveTime::MIN).and_utc().timestamp_millis());
    }

    let clock = text.get(end..)?.strip_prefix(['T', 't', ' '])?;
    let offset_at = clock.find(['Z', 'z', '+', '-']).unwrap_or(clock.len());
    let (time, offset) = clock.split_at(offset_at);
    let moment = day.and_time(NaiveTime::MIN) + parse_time(time)?;
    match offset {
        "" => Local.from_local_datetime(&moment).earliest().map(|moment| moment.timestamp_millis()),
        "Z" | "z" => Some(Utc.from_utc_datetime(&moment).timestamp_millis()),
        _ => Some(Utc.from_utc_datetime(&shift(moment, offset)?).timestamp_millis()),
    }
}

/// `HH:mm`, `HH:mm:ss` or `HH:mm:ss.fraction`, where 24:00 is the end of the day.
fn parse_time(text: &str) -> Option<TimeDelta> {
    let two = |text: &str| (text.len() == 2 && text.bytes().all(|byte| byte.is_ascii_digit())).then(|| text.parse::<i64>().ok())?;
    let mut parts = text.split(':');
    let (hours, minutes) = (two(parts.next()?)?, two(parts.next()?)?);
    let (mut seconds, mut milliseconds) = (0, 0);
    if let Some(part) = parts.next() {
        let (whole, fraction) = part.split_once('.').map_or((part, None), |(whole, fraction)| (whole, Some(fraction)));
        seconds = two(whole)?;
        if let Some(fraction) = fraction {
            if fraction.is_empty() || !fraction.bytes().all(|byte| byte.is_ascii_digit()) {
                return None;
            }
            milliseconds = format!("{fraction:0<3}")[..3].parse().ok()?;
        }
    }
    let end_of_day = hours == 24 && minutes == 0 && seconds == 0 && milliseconds == 0;
    if parts.next().is_some() || (hours > 23 && !end_of_day) || minutes > 59 || seconds > 59 {
        return None;
    }
    Some(TimeDelta::milliseconds(((hours * 60 + minutes) * 60 + seconds) * 1000 + milliseconds))
}

/// Takes an offset like +05:30 or -0800 off a local time.
fn shift(moment: NaiveDateTime, offset: &str) -> Option<NaiveDateTime> {
    let digits: String = offset[1..].split(':').collect();
    if digits.len() != 4 || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    let (hours, minutes): (i64, i64) = (digits[..2].parse().ok()?, digits[2..].parse().ok()?);
    if hours > 23 || minutes > 59 {
        return None;
    }
    let offset_from_utc = TimeDelta::minutes(hours * 60 + minutes);
    Some(if offset.starts_with('-') { moment + offset_from_utc } else { moment - offset_from_utc })
}

/// A date given as text. Anything else is no date.
pub fn date_of(value: Option<&Value>) -> Option<i64> {
    value.and_then(Value::as_str).and_then(parse_date)
}

/// A date given as text, in whole seconds since 1970.
pub fn seconds_of(value: Option<&Value>) -> Option<i64> {
    date_of(value).map(|ms| ms.div_euclid(1000))
}

/// `new Date(ms).toISOString()`.
pub fn iso(ms: i64) -> String {
    chrono::DateTime::from_timestamp_millis(ms).unwrap_or_default().format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string()
}

/// The start of a text, measured as JavaScript measures it. A character that would be
/// cut in half is left out.
pub fn prefix(text: &str, units: usize) -> &str {
    let mut left = units;
    for (index, character) in text.char_indices() {
        match left.checked_sub(character.len_utf16()) {
            Some(rest) => left = rest,
            None => return &text[..index],
        }
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn numbers_are_coerced_as_javascript_does() {
        for (value, expected) in [
            (json!(null), Some(0.0)),
            (json!(true), Some(1.0)),
            (json!(""), Some(0.0)),
            (json!(" 12.5 "), Some(12.5)),
            (json!("0x1F"), Some(31.0)),
            (json!("0x"), None),
            (json!("12px"), None),
            (json!("nan"), None),
            (json!("Infinity"), None),
            (json!("1e999"), None),
            (json!([]), Some(0.0)),
            (json!(["7"]), Some(7.0)),
            (json!([1, 2]), None),
            (json!({}), None),
        ] {
            assert_eq!(to_finite(Some(&value)), expected, "{value}");
        }
        assert_eq!(to_finite(None), None);
    }

    #[test]
    fn number_prefixes_are_read_from_headers() {
        assert_eq!(parse_int("12.9 soon"), Some(12.0));
        assert_eq!(parse_int("  -5"), Some(-5.0));
        assert_eq!(parse_int("soon"), None);
        assert_eq!(parse_int(""), None);
        assert_eq!(parse_float(" .005abc"), Some(0.005));
        assert_eq!(parse_float("4.5e-1x"), Some(0.45));
        assert_eq!(parse_float("4e"), Some(4.0));
        assert_eq!(parse_float("."), None);
        assert_eq!(parse_float("-"), None);
        assert_eq!(parse_float("n/a"), None);
    }

    #[test]
    fn halves_round_up_and_whole_numbers_have_no_fraction() {
        assert_eq!(round(64.5), 65.0);
        assert_eq!(round(-0.5), 0.0);
        assert_eq!(round(0.499_999_999_999_999_94), 0.0);
        assert_eq!(json_number(42.0).to_string(), "42");
        assert_eq!(json_number(25.5).to_string(), "25.5");
        assert_eq!(json_number(-0.0).to_string(), "0");
        assert_eq!(json_number(f64::NAN), Value::Null);
    }

    #[test]
    fn dates_are_iso_8601() {
        assert_eq!(parse_date("2027-01-05T04:00:00.997212+00:00"), Some(1_799_121_600_997));
        assert_eq!(parse_date("2027-01-05T06:00:00+02:00"), Some(1_799_121_600_000));
        assert_eq!(parse_date("2027-01-05"), Some(1_799_107_200_000));
        for text in [
            "",
            "soon",
            "2027-13-01",
            "2027-01-05T25:00:00Z",
            "2027-01-05T04",
            "2027-01-05T04:00:00+5",
            "Tue, 05 Jan 2027 04:00:00 GMT",
            "2027é",
        ] {
            assert_eq!(parse_date(text), None, "{text}");
        }
        assert_eq!(iso(1_799_121_600_997), "2027-01-05T04:00:00.997Z");
    }

    #[test]
    fn text_is_cut_by_utf_16_units_without_breaking_a_character() {
        assert_eq!(prefix("abcdef", 3), "abc");
        assert_eq!(prefix("a😀b", 2), "a");
        assert_eq!(prefix("a😀b", 3), "a😀");
        assert_eq!(prefix("é", 5), "é");
    }
}
