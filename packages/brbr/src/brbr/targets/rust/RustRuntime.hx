package brbr.targets.rust;

/**
    Headerless runtime shim sources for the standard library, emitted on
    demand under the configured runtime package.
**/
class RustRuntime {
    public static final EXCEPTION_SOURCE = '
use crate::runtime::u_string::UString;

#[derive(Clone)]
pub struct Exception;

impl Exception {
    // The haxe.Exception base carries a message string on other targets; the
    // rust marker form has no storage, so a message read lowers to the empty
    // string, matching the kotlin `?: ""` mapping.
    pub fn get_message(&self) -> UString {
        UString::new()
    }
}
';

    /** The Functional shim is precision-parameterized: sum_of_float keeps
        the element binding at the Float width (f32 mode binds f32, f64 mode
        binds f64), but the accumulator is binary64 with one closing
        narrowing, matching std.Functional.sumOfFloat on the JVM/Kotlin
        reference (AccurateSum.of depends on it: thirty 16.0 advances must
        total exactly 480; a binary32 accumulator yields 479.99982). */
    public static function functionalSource():String {
        // The template text is precision-independent: the element binding is
        // the crate alias (FnMut(&T) -> crate::TiqianFloat) and the
        // accumulator is the fixed binary64 literal 0.0f64, so no
        // generation-time precision switch is needed here.
        return '
pub struct Functional;

impl Functional {
    pub fn for_each<T, F>(arr: &Vec<T>, mut f: F)
    where
        F: FnMut(&T),
    {
        for item in arr {
            f(item);
        }
    }

    pub fn sum_of_float<T, F>(arr: &Vec<T>, mut f: F) -> crate::TiqianFloat
    where
        F: FnMut(&T) -> crate::TiqianFloat,
    {
        let mut total = 0.0f64;
        for item in arr {
            total += f(item) as f64;
        }
        total as crate::TiqianFloat
    }
}
';
    }


    public static final SHA256_SOURCE = '
pub struct Sha256;

impl Sha256 {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];

    pub fn make(input: &[u8]) -> Vec<u8> {
        let mut h: [u32; 8] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ];
        let bit_len = (input.len() as u64).wrapping_mul(8);
        let mut msg = Vec::with_capacity(((input.len() + 9 + 63) / 64) * 64);
        msg.extend_from_slice(input);
        msg.push(0x80);
        while (msg.len() % 64) != 56 {
            msg.push(0);
        }
        msg.extend_from_slice(&bit_len.to_be_bytes());

        let mut w = [0u32; 64];
        let mut offset = 0usize;
        while offset < msg.len() {
            let chunk = &msg[offset..offset + 64];
            let mut i = 0usize;
            while i < 16 {
                let b = i * 4;
                w[i] = u32::from_be_bytes([chunk[b], chunk[b + 1], chunk[b + 2], chunk[b + 3]]);
                i += 1;
            }
            while i < 64 {
                let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
                let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
                w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
                i += 1;
            }
            let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh) =
                (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]);
            let mut j = 0usize;
            while j < 64 {
                let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
                let ch = (e & f) ^ ((!e) & g);
                let temp1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(Self::K[j]).wrapping_add(w[j]);
                let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
                let maj = (a & b) ^ (a & c) ^ (b & c);
                let temp2 = s0.wrapping_add(maj);
                hh = g;
                g = f;
                f = e;
                e = d.wrapping_add(temp1);
                d = c;
                c = b;
                b = a;
                a = temp1.wrapping_add(temp2);
                j += 1;
            }
            h[0] = h[0].wrapping_add(a);
            h[1] = h[1].wrapping_add(b);
            h[2] = h[2].wrapping_add(c);
            h[3] = h[3].wrapping_add(d);
            h[4] = h[4].wrapping_add(e);
            h[5] = h[5].wrapping_add(f);
            h[6] = h[6].wrapping_add(g);
            h[7] = h[7].wrapping_add(hh);
            offset += 64;
        }

        let mut out = Vec::with_capacity(32);
        for word in h.iter() {
            out.extend_from_slice(&word.to_be_bytes());
        }
        out
    }
}
';

    public static final BYTES_BUFFER_SOURCE = '
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BytesBuffer {
    bytes: Vec<u8>,
}

impl Default for BytesBuffer {
    fn default() -> Self {
        Self::new()
    }
}

impl BytesBuffer {
    pub fn new() -> Self {
        Self { bytes: Vec::new() }
    }

    pub fn add_byte(&mut self, byte: u8) {
        self.bytes.push(byte);
    }

    pub fn add(&mut self, bytes: &[u8]) {
        self.bytes.extend_from_slice(bytes);
    }

    pub fn get_bytes(&self) -> Vec<u8> {
        self.bytes.clone()
    }
}
';

    public static function fpHelperSource(isF32:Bool):String {
        var fpTy = isF32 ? "f32" : "f64";
        var floatToI32Body = isF32 ? "v.to_bits() as i32" : "(v as f32).to_bits() as i32";
        var i32ToFloatBody = isF32 ? "f32::from_bits(v as u32)" : "f32::from_bits(v as u32) as f64";
        var i64ToDoubleBody = isF32 ? "f64::from_bits(bits) as f32" : "f64::from_bits(bits)";
        var doubleToI64Body = isF32 ? "(v as f64).to_bits() as i64" : "v.to_bits() as i64";
        return '
use crate::runtime::u_string::UString;

pub struct FPHelper;

pub struct Int64Halves {
    pub high: u32,
    pub low: u32,
}

impl FPHelper {
    pub fn format_float(v: crate::TiqianFloat) -> UString {
        #[cfg(feature = "f32")]
        return Self::format_float_f32(v);
        #[cfg(not(feature = "f32"))]
        return Self::format_float_f64(v);
    }

    pub fn format_float_f64(v: f64) -> UString {
        if v.is_nan() { return UString::from("NaN"); }
        if v == f64::INFINITY { return UString::from("Infinity"); }
        if v == f64::NEG_INFINITY { return UString::from("-Infinity"); }
        UString::from(Self::format_float_text(v.to_string()).as_str())
    }

    pub fn format_float_f32(v: f32) -> UString {
        if v.is_nan() { return UString::from("NaN"); }
        if v == f32::INFINITY { return UString::from("Infinity"); }
        if v == f32::NEG_INFINITY { return UString::from("-Infinity"); }
        UString::from(Self::format_float_text(v.to_string()).as_str())
    }

    fn format_float_text(mut text: String) -> String {
        if text == "0" || text == "-0" { return "0".to_string(); }
        text = text.replace("E", "e");
        let negative = text.starts_with("-");
        if negative { text = text[1..].to_string(); }
        let parts: Vec<&str> = text.split("e").collect();
        let mantissa = parts[0].to_string();
        let exponent: i32 = if parts.len() == 2 { parts[1].parse().unwrap_or(0) } else { 0 };
        let dot = mantissa.find(".").unwrap_or(mantissa.len());
        let mut digits = mantissa.replace(".", "");
        let mut position = dot as i32 + exponent;
        while digits.len() > 1 && digits.starts_with("0") { digits.remove(0); position -= 1; }
        if position >= -5 && position <= 21 {
            let mut plain = if position <= 0 { format!("0.{}{}", "0".repeat((-position) as usize), digits) }
                else if position as usize >= digits.len() { format!("{}{}", digits, "0".repeat(position as usize - digits.len())) }
                else { format!("{}.{}", &digits[..position as usize], &digits[position as usize..]) };
            while plain.contains(".") && plain.ends_with("0") { plain.pop(); }
            if plain.ends_with(".") { plain.pop(); }
            return if negative { format!("-{}", plain) } else { plain };
        }
        while digits.len() > 1 && digits.ends_with("0") { digits.pop(); }
        let sci = position - 1;
        let mantissa = if digits.len() == 1 { digits } else { format!("{}.{}", &digits[..1], &digits[1..]) };
        if negative { format!("-{}e{}{}", mantissa, if sci >= 0 { "+" } else { "" }, sci) }
        else { format!("{}e{}{}", mantissa, if sci >= 0 { "+" } else { "" }, sci) }
    }

    // The two 64-bit FPHelper value edges carry the binary32 bit pattern,
    // like every other backend: floatToI32 reads the f32 bit pattern
    // with no truncation toward zero, and i32ToFloat reinterprets
    // the i32 as raw binary32 bits with no numeric widening
    // (feature spec 23; FpText round-trips compare bit patterns).
    pub fn float_to_i32(v: ' + fpTy + ') -> i32 {
        ' + floatToI32Body + '
    }

    pub fn i32_to_float(v: i32) -> ' + fpTy + ' {
        ' + i32ToFloatBody + '
    }

    pub fn f32_to_i32(v: f32) -> i32 {
        i32::from_ne_bytes(v.to_bits().to_ne_bytes())
    }

    pub fn i32_to_f32(v: i32) -> f32 {
        f32::from_bits(v as u32)
    }

    pub fn i64_to_double(low: u32, high: u32) -> ' + fpTy + ' {
        let h = high.to_be_bytes();
        let l = low.to_be_bytes();
        let bits = u64::from_be_bytes([h[0], h[1], h[2], h[3], l[0], l[1], l[2], l[3]]);
        ' + i64ToDoubleBody + '
    }

    pub fn double_to_i64(v: ' + fpTy + ') -> i64 {
        ' + doubleToI64Body + '
    }

    // Binary32 variants of the two value edges: the same 8 wire bytes
    // decode to the f64 value, then round once to the module real; the
    // reverse widens losslessly before the bit conversion. Only the
    // float-precision=f32 build references them (feature spec 23).
    pub fn i64_to_f32(low: u32, high: u32) -> f32 {
        f32::from_bits(Self::f64_halves_to_f32_bits(low, high))
    }

    fn f64_halves_to_f32_bits(low: u32, high: u32) -> u32 {
        let sign = high >> 31;
        let exp11 = high >> 20 & 2047;
        if exp11 == 2047 {
            if (high & 1048575) == 0 && low == 0 {
                return sign << 31 | 2139095040;
            }
            return sign << 31 | 2139095040 | 4194304 | high >> 10 & 1023;
        }
        if exp11 == 0 {
            return sign << 31;
        }
        let mant_high = high & 1048575;
        let mut sig24 = 8388608 | mant_high << 3 | low >> 29;
        let dropped = low & 536870911;
        let half = 268435456;
        if dropped > half || dropped == half && (sig24 & 1) == 1 {
            sig24 = sig24.wrapping_add(1);
        }
        let mut e2 = exp11;
        if sig24 == 16777216 {
            sig24 = 8388608;
            e2 = e2.wrapping_add(1);
        }
        if e2 >= 1151 {
            return sign << 31 | 2139095040;
        }
        if e2 >= 897 {
            return sign << 31 | (e2 - 896) << 23 | sig24 & 8388607;
        }
        sign << 31 | Self::subnormal_target(mant_high, low, 896 - e2)
    }

    fn subnormal_target(mant_high: u32, low: u32, k: u32) -> u32 {
        if k >= 24 { return 0; }
        let top = (1048576 | mant_high) << 2 | low >> 30;
        let rest = low & 1073741823;
        let half_rest = 536870912;
        let mut h = if k == 0 { top } else { top >> k };
        if k == 0 {
            if rest > half_rest || rest == half_rest && (h & 1) == 1 { h = h.wrapping_add(1); }
        } else {
            let r = top & ((1 << k) - 1);
            let half_r = 1 << (k - 1);
            if r > half_r || r == half_r && rest > 0 || r == half_r && rest == 0 && (h & 1) == 1 { h = h.wrapping_add(1); }
        }
        if h == 8388608 { return 8388608; }
        h
    }

    pub fn f32_to_i64(v: f32) -> i64 {
        ' + (isF32 ? "Self::double_to_i64(v)" : "Self::double_to_i64(v as f64)") + '
    }
}
';
    }

    public static final FP_HELPER_SOURCE = fpHelperSource(false);

    /** Business u32 text read with sign reinterpretation: Haxe Int is
        u32 in business modules, so a negative Int stored as its two's
        complement bits must print as the signed i32 the source authored
        (T5). Resident modules already render i32 and never call this. */
    public static final INT_TEXT_SOURCE = '
pub struct IntText;

impl IntText {
    pub fn int_text(v: u32) -> String {
        i32::from_ne_bytes(v.to_ne_bytes()).to_string()
    }
}
';

    public static final CONSOLE_SOURCE = '
use crate::runtime::u_string::UStr;

pub struct Console;

impl Console {
    pub fn log(message: &UStr) {
        println!("{}", message.to_utf8_lossy());
    }
    pub fn error(message: &UStr) {
        eprintln!("{}", message.to_utf8_lossy());
    }
}
';

    public static final PROCESS_SOURCE = '
pub struct Process;

use crate::runtime::u_string::{UStr, UString};
use crate::std::process::{ProcessEnv, ProcessResult};

impl Process {
    pub fn exit(code: i32) -> ! {
        std::process::exit(code);
    }

    pub fn args() -> Vec<UString> {
        let mut raw = std::env::args();
        raw.next();
        let mut out = Vec::new(); for argument in raw { out.push(UString::from(argument.as_str())); } out
    }

    pub fn try_cwd() -> Result<UString, String> {
        match std::env::current_dir() {
            Ok(path) => Ok(UString::from(path.to_string_lossy().as_ref())),
            Err(error) => Err(error.to_string()),
        }
    }

    pub fn cwd() -> UString {
        Self::try_cwd().unwrap_or_default()
    }

    pub fn try_run(command: &UStr, args: &Vec<UString>, cwd: &UStr, env: &Vec<ProcessEnv>) -> Result<ProcessResult, String> {
        let mut child = std::process::Command::new(command.to_utf8_lossy());
        for arg in args {
            child.arg(arg.to_utf8_lossy());
        }
        child.current_dir(cwd.to_utf8_lossy());
        for entry in env {
            child.env(entry.name.to_utf8_lossy(), entry.value.to_utf8_lossy());
        }
        match child.output() {
            Ok(output) => Ok(ProcessResult {
                code: u32::try_from(output.status.code().unwrap_or(1)).unwrap_or(1),
                stdout: UString::from(String::from_utf8_lossy(&output.stdout).as_ref()),
                stderr: UString::from(String::from_utf8_lossy(&output.stderr).as_ref()),
            }),
            Err(error) => Err(error.to_string()),
        }
    }

    pub fn run(command: &UStr, args: &Vec<UString>, cwd: &UStr, env: &Vec<ProcessEnv>) -> ProcessResult {
        match Self::try_run(command, args, cwd, env) {
            Ok(res) => res,
            Err(err) => ProcessResult {
                code: 1,
                stdout: UString::new(),
                stderr: UString::from(err.as_str()),
            },
        }
    }
}
';

    public static final PROCESS_LITE_SOURCE = '
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Default)]
pub struct ProcessEnv {
    pub name: String,
    pub value: String,
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Default)]
pub struct ProcessResult {
    pub code: i32,
    pub stdout: String,
    pub stderr: String,
}

pub struct Process;

use crate::runtime::u_string::UString;

impl Process {
    pub fn exit(code: i32) -> ! {
        std::process::exit(code);
    }

    pub fn args() -> Vec<UString> {
        let mut raw = std::env::args();
        raw.next();
        let mut out = Vec::new(); for argument in raw { out.push(UString::from(argument.as_str())); } out
    }

    pub fn try_cwd() -> Result<String, String> {
        match std::env::current_dir() {
            Ok(path) => Ok(path.to_string_lossy().into_owned()),
            Err(error) => Err(error.to_string()),
        }
    }

    pub fn cwd() -> String {
        Self::try_cwd().unwrap_or_default()
    }

    pub fn platform() -> String {
        let os = std::env::consts::OS;
        if os == "macos" { "darwin".to_string() } else { os.to_string() }
    }

    pub fn run(command: String, args: Vec<String>, cwd: String, env: Vec<ProcessEnv>) -> ProcessResult {
        let mut child = std::process::Command::new(command);
        for arg in args {
            child.arg(arg);
        }
        if !cwd.is_empty() {
            child.current_dir(cwd);
        }
        for entry in env {
            child.env(entry.name, entry.value);
        }
        match child.output() {
            Ok(output) => ProcessResult {
                code: output.status.code().unwrap_or(1),
                stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
                stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
            },
            Err(err) => ProcessResult {
                code: 1,
                stdout: String::new(),
                stderr: err.to_string(),
            },
        }
    }
}
';

    /**
        The process-local environment overlay of std.Env
        (docs/specs/stdlib/17-platform-modules.md). Rust can write the
        process environment, but cargo runs the generated tests in
        parallel and std::env::set_var is unsafe under concurrency
        (edition 2024); every std.Env call routes through this overlay,
        which records the writes and falls back to the host for the keys
        it has never seen. Get and set therefore operate on one
        environment view.
    **/
    public static final ENV_SOURCE = '
use std::cell::RefCell;
use std::collections::HashMap;
use std::collections::HashSet;

use crate::runtime::u_string::{UStr, UString};

thread_local! {
    static SET_VALUES: RefCell<HashMap<String, String>> = RefCell::new(HashMap::new());
    static REMOVED_KEYS: RefCell<HashSet<String>> = RefCell::new(HashSet::new());
}

pub struct Env;

impl Env {
    pub fn get(key: &UStr) -> Option<UString> {
        let host_key = key.to_utf8_lossy();
        if REMOVED_KEYS.with(|removed| removed.borrow().contains(host_key.as_str())) {
            return None;
        }
        if let Some(value) = SET_VALUES.with(|set| set.borrow().get(host_key.as_str()).cloned()) {
            return Some(UString::from(value.as_str()));
        }
        match std::env::var(host_key) {
            Ok(value) => Some(UString::from(value.as_str())),
            Err(_) => None,
        }
    }

    pub fn set(key: &UStr, value: &UStr) {
        let host_key = key.to_utf8_lossy();
        REMOVED_KEYS.with(|removed| {
            removed.borrow_mut().remove(host_key.as_str());
        });
        let host_value = value.to_utf8_lossy();
        SET_VALUES.with(|set| {
            set.borrow_mut().insert(host_key, host_value);
        });
    }

    pub fn remove(key: &UStr) {
        let host_key = key.to_utf8_lossy();
        SET_VALUES.with(|set| {
            set.borrow_mut().remove(host_key.as_str());
        });
        REMOVED_KEYS.with(|removed| {
            removed.borrow_mut().insert(host_key);
        });
    }
}
';

    /**
        The std.Fs backing module (docs/specs/stdlib/17-platform-modules.md).
        Each fallible method maps to the std::fs operation the spec rules
        and returns Result<T, FsError>: a host failure stays a value in the
        domain the emitter maps onto std.FsException, never a panic
        (docs/specs/features/06-errors-and-results.md). is_directory stays
        total because the spec rules a missing path as false. The calls
        lower through the normal shim path, so the calling file carries no
        host import.
    **/
    public static final FS_SOURCE = '
pub struct Fs;

use crate::runtime::u_string::{UStr, UString};

/// One normalized kind of a host filesystem failure. The host error set is
/// open and OS-specific, so std.Fs identity is (operation, path, kind) and
/// the host text is display detail only.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FsErrorKind {
    NotFound,
    PermissionDenied,
    NotDirectory,
    IsDirectory,
    AlreadyExists,
    InvalidInput,
    Unavailable,
    Other,
}

/// A host filesystem failure carried as a value. `operation`/`path`/`kind`
/// are the comparable identity; `native_detail` is the raw host error text,
/// empty for Unavailable (a synthesized kind with no host text).
#[derive(Debug, Clone, PartialEq)]
pub struct FsError {
    pub operation: UString,
    pub path: UString,
    pub kind: FsErrorKind,
    pub native_detail: UString,
}

impl FsError {
    fn classify(error: &std::io::Error) -> FsErrorKind {
        match error.kind() {
            std::io::ErrorKind::NotFound => FsErrorKind::NotFound,
            std::io::ErrorKind::PermissionDenied => FsErrorKind::PermissionDenied,
            std::io::ErrorKind::NotADirectory => FsErrorKind::NotDirectory,
            std::io::ErrorKind::IsADirectory => FsErrorKind::IsDirectory,
            std::io::ErrorKind::AlreadyExists => FsErrorKind::AlreadyExists,
            std::io::ErrorKind::InvalidInput => FsErrorKind::InvalidInput,
            std::io::ErrorKind::Unsupported => FsErrorKind::Unavailable,
            _ => FsErrorKind::Other,
        }
    }

    fn host(operation: &str, path: &UStr, error: std::io::Error) -> FsError {
        let path_text = path.to_utf8_lossy();
        let kind = FsError::classify(&error);
        // Unavailable is the synthesized kind: it carries no host text.
        let native_detail = match kind {
            FsErrorKind::Unavailable => String::new(),
            _ => error.to_string(),
        };
        FsError {
            operation: UString::from(operation),
            path: UString::from(path_text.as_str()),
            kind,
            native_detail: UString::from(native_detail.as_str()),
        }
    }
}

impl std::fmt::Display for FsError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
        write!(formatter, "{}: {}", self.path, self.native_detail)
    }
}

impl std::error::Error for FsError {}

impl Fs {
    pub fn exists(path: &UStr) -> bool {
        std::path::Path::new(path.to_utf8_lossy().as_str()).exists()
    }

    pub fn read_text(path: &UStr) -> Result<UString, FsError> {
        let bytes = std::fs::read(path.to_utf8_lossy().as_str())
            .map_err(|e| FsError::host("readText", path, e))?;
        Ok(UString::from(String::from_utf8_lossy(&bytes).into_owned().as_str()))
    }

    pub fn write_text(path: &UStr, data: &UStr) -> Result<bool, FsError> {
        std::fs::write(path.to_utf8_lossy().as_str(), data.as_bytes())
            .map(|_| true)
            .map_err(|e| FsError::host("writeText", path, e))
    }

    pub fn append_text(path: &UStr, data: &UStr) -> Result<bool, FsError> {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path.to_utf8_lossy().as_str())
            .map_err(|e| FsError::host("appendText", path, e))?;
        file.write_all(&data.as_bytes())
            .map(|_| true)
            .map_err(|e| FsError::host("appendText", path, e))
    }

    pub fn make_dirs(path: &UStr) -> Result<bool, FsError> {
        std::fs::create_dir_all(path.to_utf8_lossy().as_str())
            .map(|_| true)
            .map_err(|e| FsError::host("makeDirs", path, e))
    }

    pub fn read_dir(path: &UStr) -> Result<Vec<UString>, FsError> {
        let entries = std::fs::read_dir(path.to_utf8_lossy().as_str())
            .map_err(|e| FsError::host("readDir", path, e))?;
        let mut names = Vec::new();
        for entry in entries {
            // F7 (Claude review): match-rewrite removes the loop-body closure so
            // reference/rust stays closure-free (loop-structure rule).
            let entry = match entry { Ok(e) => e, Err(e) => return Err(FsError::host("readDir", path, e)) };
            names.push(UString::from(entry.file_name().to_string_lossy().into_owned().as_str()));
        }
        Ok(names)
    }

    pub fn is_directory(path: &UStr) -> bool {
        match std::fs::metadata(path.to_utf8_lossy().as_str()) {
            Ok(metadata) => metadata.is_dir(),
            Err(_) => false,
        }
    }

    pub fn delete_file(path: &UStr) -> Result<bool, FsError> {
        std::fs::remove_file(path.to_utf8_lossy().as_str())
            .map(|_| true)
            .map_err(|e| FsError::host("deleteFile", path, e))
    }

    pub fn delete_tree(path: &UStr) -> Result<bool, FsError> {
        let text = path.to_utf8_lossy();
        let metadata = std::fs::symlink_metadata(text.as_str())
            .map_err(|e| FsError::host("deleteTree", path, e))?;
        if !metadata.is_dir() {
            return Err(FsError {
                operation: UString::from("deleteTree"),
                path: UString::from(text.as_str()),
                kind: FsErrorKind::NotDirectory,
                native_detail: UString::from("ENOTDIR"),
            });
        }
        std::fs::remove_dir_all(text.as_str())
            .map(|_| true)
            .map_err(|e| FsError::host("deleteTree", path, e))
    }

    pub fn rename(from: &UStr, to: &UStr) -> Result<bool, FsError> {
        std::fs::rename(from.to_utf8_lossy().as_str(), to.to_utf8_lossy().as_str())
            .map(|_| true)
            .map_err(|e| FsError::host("rename", from, e))
    }
}
';

    public static final TEST_SOURCE = 'use std::cell::RefCell;
use std::fs::OpenOptions;
use std::io::Write;

thread_local! {
    static CURRENT_TEST: RefCell<Option<String>> = RefCell::new(None);
}

// Host edges of the test runtime (P6): the runner state, the language
// raise, and the result-file edge. The assertion checks and canonical
// formatting live in runtime.TestCore, compiled beside this module.
pub fn current_test_id() -> String {
    CURRENT_TEST.with(|cur| cur.borrow().clone().unwrap_or_default())
}

// The wall-clock budget of one test in milliseconds, read from the
// environment on every run and never at generation time, so one
// generated tree serves every budget. A value that is absent,
// unparsable, or not positive falls back to 5000. The runner carries
// no timer of its own: it reports the test a harness stopped, so this
// check is the only timeout a body that returned late is caught by.
fn timeout_budget_ms() -> u128 {
    let parsed = std::env::var("BORING_TEST_TIMEOUT_MS")
        .ok()
        .and_then(|raw| raw.trim().parse::<u128>().ok());
    match parsed {
        Some(value) if value > 0 => value,
        _ => 5000,
    }
}

// A test this target excludes (feature spec 19): the entry does not
// run the body and writes the not-applicable record instead, so the
// id stays in the cross-target set.
pub fn record_not_applicable(id: &str, name: &str) {
    record_result(id, name, "not_applicable", None);
}

pub fn run<F: FnOnce()>(id: &str, name: &str, body: F) {
    CURRENT_TEST.with(|cur| {
        *cur.borrow_mut() = Some(id.to_string());
    });
    let budget_ms = timeout_budget_ms();
    let started_at = std::time::Instant::now();
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(body));
    CURRENT_TEST.with(|cur| {
        *cur.borrow_mut() = None;
    });
    match result {
        Ok(_) => {
            if started_at.elapsed().as_millis() >= budget_ms {
                // A body that returned at or past the budget raises
                // through the same path as a failed assertion: the fail
                // line carries the timeout message and the raise travels
                // on, so the runner reports the test as failed too.
                let msg = format!("this test timed out after {}ms (body took {}ms)", budget_ms, started_at.elapsed().as_millis());
                record_result(id, name, "fail", Some(&msg));
                std::panic::resume_unwind(Box::new(msg));
            }
            record_result(id, name, "pass", None);
        }
        Err(err) => {
            let msg = if let Some(s) = err.downcast_ref::<String>() {
                s.clone()
            } else if let Some(s) = err.downcast_ref::<&str>() {
                s.to_string()
            } else {
                "test panicked".to_string()
            };
            record_result(id, name, "fail", Some(&msg));
            std::panic::resume_unwind(err);
        }
    }
}

fn escape_json(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            \'"\' => out.push_str(r#"\\""#),
            \'\\\\\' => out.push_str(r#"\\\\"#),
            \'\\n\' => out.push_str(r#"\\n"#),
            \'\\r\' => out.push_str(r#"\\r"#),
            \'\\t\' => out.push_str(r#"\\t"#),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out
}

fn record_result(id: &str, name: &str, verdict: &str, message: Option<&str>) {
    let json_line = if verdict == "not_applicable" {
        format!(
            "{{\\"id\\":\\"{}\\",\\"name\\":\\"{}\\",\\"verdict\\":\\"not_applicable\\"}}\\n",
            escape_json(id),
            escape_json(name),
        )
    } else if verdict == "fail" {
        format!(
            "{{\\"id\\":\\"{}\\",\\"name\\":\\"{}\\",\\"verdict\\":\\"fail\\",\\"message\\":\\"{}\\"}}\\n",
            escape_json(id),
            escape_json(name),
            escape_json(message.unwrap_or("")),
        )
    } else {
        format!(
            "{{\\"id\\":\\"{}\\",\\"name\\":\\"{}\\",\\"verdict\\":\\"pass\\"}}\\n",
            escape_json(id),
            escape_json(name),
        )
    };
    let file_path = std::env::var("BORING_TEST_RESULTS").unwrap_or_else(|_| "out/test-results/rust.jsonl".to_string());
    if let Some(parent) = std::path::Path::new(&file_path).parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&file_path) {
        let _ = file.write_all(json_line.as_bytes());
    }
}';

    /**
        Business ABI adapters appended to the compiled runtime.UString class
        in u_string.rs
        (docs/specs/stdlib/10-unicode-string-access.md). Business modules
        render haxe Int as u32 while the resident class renders i32, and
        Null and Array results have no call-site cast machinery, so the
        adapters cast once here. substring, substr, and the unit-to-byte
        helper keep their P3 requirement: the UTF-16 unit bounds of the
        haxe substring and substr members lower into them directly.
    **/
    public static final USTRING_ABI_SOURCE = '
// Business ABI adapters over the resident UString class: Int arguments
// arrive unsigned (u32) and results return u32; the class works in i32.
// slice and substring keep i32 bounds because negative bounds are part
// of their clamping rule. The class lives in this same module, so
// the adapters name it directly without an import.
pub fn count(s: &str) -> u32 {
    u32::try_from(UString::u_string_count(s)).unwrap_or(0)
}

// The String.length member counts UTF-16 code units on every target
// (stdlib/15). The storage here is UTF-8, so a walk over chars() counts
// scalar values and gives one count for a surrogate pair; encode_utf16
// yields the units the member reports.
pub fn unit_count(s: &str) -> u32 {
    let n = if s.is_ascii() { s.len() } else { s.encode_utf16().count() };
    u32::try_from(n).unwrap_or(0)
}

// The UTF-16 code-unit vector of a string, built once. Per-character
// loops that read length and per-index units lower against this vector
// instead of rescanning the UTF-8 source on every access, which turns a
// per-character scan into a quadratic blow-up on large blocks.
pub fn units(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

// The single UTF-16 unit at `index` read from a precomputed unit vector,
// the O(1) form of String.charCodeAt. It answers None past the last unit,
// matching the unit_at read it replaces, so the call-site unwrap (or the
// nullable Option context) rides the same machinery unchanged.
pub fn unit_at_from(units: &[u16], index: u32) -> Option<u32> {
    match units.get(usize::try_from(index).unwrap_or(0)) {
        Some(u) => Some(u32::from(*u)),
        None => None,
    }
}

// The single UTF-16 unit at `index` as an owned one-unit String, the
// O(1) form of String.charAt; an out-of-range index yields the empty
// string, matching charAt past the end.
pub fn char_at_from(units: &[u16], index: u32) -> String {
    let i = usize::try_from(index).unwrap_or(0);
    if i < units.len() {
        String::from_utf16_lossy(&units[i..i + 1])
    } else {
        String::new()
    }
}

// The code-point read that std.UString.at lowers to: the index counts
// characters and the value is one code point, so a surrogate pair
// occupies one address and yields its combined code point.
pub fn at(s: &str, index: u32) -> Option<u32> {
    let mut remaining = index;
    for c in s.chars() {
        if remaining == 0 {
            return Some(u32::from(c));
        }
        remaining -= 1;
    }
    None
}

// The unit read that String.charCodeAt lowers to (stdlib spec 15): the
// index counts UTF-16 code units, so each half of a surrogate pair
// carries its own address and the value is the unit, never the combined
// code point. An index past the last unit answers None, never a panic.
pub fn unit_at(s: &str, index: u32) -> Option<u32> {
    let mut remaining = index;
    for unit in s.encode_utf16() {
        if remaining == 0 {
            return Some(u32::from(unit));
        }
        remaining -= 1;
    }
    None
}

pub fn split(s: &str, separator: &str) -> Vec<String> {
    let source: Vec<u16> = s.encode_utf16().collect();
    let needle: Vec<u16> = separator.encode_utf16().collect();
    if needle.is_empty() {
        let mut out = Vec::new();
        for unit in source {
            out.push(String::from_utf16_lossy(&[unit]));
        }
        return out;
    }
    let mut out = Vec::new();
    let mut start = 0usize;
    let mut cursor = 0usize;
    while cursor + needle.len() <= source.len() {
        if &source[cursor..cursor + needle.len()] == needle {
            out.push(String::from_utf16_lossy(&source[start..cursor]));
            cursor += needle.len();
            start = cursor;
        } else {
            cursor += 1;
        }
    }
    out.push(String::from_utf16_lossy(&source[start..]));
    out
}

pub fn slice(s: &str, from: i32, to: i32) -> String {
    UString::u_string_slice(s, from, to)
}

pub fn to_code_points(s: &str) -> Vec<u32> {
    let mut out = Vec::new();
    for code in UString::u_string_to_code_points(s) {
        out.push(u32::try_from(code).unwrap_or(0));
    }
    out
}

pub fn from_code_point(code: u32) -> String {
    UString::u_string_from_code_point(i32::try_from(code).unwrap_or(0))
}

pub fn from_code_points(codes: &Vec<u32>) -> String {
    let mut inner = Vec::with_capacity(codes.len());
    for index in 0..codes.len() {
        inner.push(i32::try_from(codes[index]).unwrap_or(0));
    }
    UString::u_string_from_code_points(&mut inner)
}

// substring keeps i32 bounds for the same clamping reason as slice:
// negative bounds are part of the haxe substring rule.
pub fn substring(s: &str, from: i32, to: i32) -> String {
    let mut start = if from < 0 { 0u32 } else { u32::try_from(from).unwrap_or(0) };
    let mut end = if to < 0 { 0u32 } else { u32::try_from(to).unwrap_or(0) };
    if start > end {
        let tmp = start;
        start = end;
        end = tmp;
    }
    let byte_start = unit_index(s, start, true);
    let byte_end = unit_index(s, end, false);
    if byte_start >= byte_end {
        return String::new();
    }
    s[byte_start..byte_end].to_string()
}

pub fn substring_from(s: &str, from: i32) -> String {
    let start = if from < 0 { 0u32 } else { u32::try_from(from).unwrap_or(0) };
    s[unit_index(s, start, true)..].to_string()
}

// substr keeps i32 bounds like substring, and it addresses the same
// UTF-16 unit sequence: the position and the length count units, and
// the two unit bounds convert to byte boundaries through unit_index
// before the slice. A negative pos counts from the end of the unit
// sequence per the std rule. A negative len is unspecified in the
// std (std/String.hx), so this runtime returns the empty string,
// matching the JavaScript target, and features/08 rules the shared
// domain to non-negative len values.
pub fn substr(s: &str, pos: i32, len: Option<i32>) -> String {
    match len {
        Some(l) if l < 0 => return String::new(),
        _ => {}
    }
    let units = i64::try_from(s.encode_utf16().count()).unwrap_or(0);
    let start = if pos < 0 {
        let back = i64::from(pos).saturating_neg();
        if units > back { units - back } else { 0 }
    } else {
        if i64::from(pos) > units { units } else { i64::from(pos) }
    };
    let end = match len {
        None => units,
        Some(l) => {
            let raw = start + i64::from(l);
            if raw > units { units } else { raw }
        }
    };
    let byte_start = unit_index(s, u32::try_from(start).unwrap_or(0), true);
    let byte_end = unit_index(s, u32::try_from(end).unwrap_or(0), false);
    if byte_start >= byte_end {
        return String::new();
    }
    s[byte_start..byte_end].to_string()
}

// Haxe Std.parseFloat lowers here. The token must match the full decimal
// grammar after trimming the fixed whitespace set; any partial or
// nonfinite spelling yields NaN.
pub fn parse_f64(s: &str) -> f64 {
    let t = trim_fixed(s);
    if !valid_decimal_token(t.as_bytes()) {
        return f64::NAN;
    }
    // parse_f64 keeps the protocol f64 width even under the f32 build;
    // parse_f32 is the separate TiqianFloat-width edge.
    t.parse::<f64>().unwrap_or(f64::NAN)
}

// Binary32 edge of the same lowering for the float-precision=f32 lane.
pub fn parse_f32(s: &str) -> f32 {
    let t = trim_fixed(s);
    if !valid_decimal_token(t.as_bytes()) {
        return f32::NAN;
    }
    t.parse::<f32>().unwrap_or(f32::NAN)
}

// Haxe Std.parseInt lowers here: an optional sign, an optional 0x or 0X
// prefix, digits of the implied radix, and the i32 range gate; every
// other shape yields None.
pub fn parse_i32(s: &str) -> Option<i32> {
    let t = trim_fixed(s);
    let b = t.as_bytes();
    let mut i = 0;
    let negative = i < b.len() && b[i] == 0x2D;
    if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
        i += 1;
    }
    let hexadecimal = i + 1 < b.len() && b[i] == 0x30 && (b[i + 1] == 0x78 || b[i + 1] == 0x58);
    if hexadecimal {
        i += 2;
    }
    let start = i;
    while i < b.len() {
        let matched = if hexadecimal { b[i].is_ascii_hexdigit() } else { b[i].is_ascii_digit() };
        if !matched {
            break;
        }
        i += 1;
    }
    if i == start || i != b.len() {
        return None;
    }
    let radix = if hexadecimal { 16u32 } else { 10u32 };
    let magnitude = match u32::from_str_radix(&t[start..], radix) {
        Ok(value) => value,
        Err(_) => return None,
    };
    let signed = if negative { -i64::from(magnitude) } else { i64::from(magnitude) };
    i32::try_from(signed).ok()
}

// The whitespace set of the Haxe scanners: space plus the ASCII control
// range 9 through 13. Unicode whitespace beyond it stays in the token and
// fails validation.
fn trim_fixed(s: &str) -> &str {
    s.trim_matches(|c: char| c == \' \' || matches!(c, \'\\t\'..=\'\\r\'))
}

fn valid_decimal_token(b: &[u8]) -> bool {
    let mut i = 0;
    if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
        i += 1;
    }
    let mut digits = 0;
    while i < b.len() && b[i].is_ascii_digit() {
        i += 1;
        digits += 1;
    }
    if i < b.len() && b[i] == 0x2E {
        i += 1;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
            digits += 1;
        }
    } else if digits == 0 {
        return false;
    }
    if digits == 0 {
        return false;
    }
    if i < b.len() && (b[i] == 0x65 || b[i] == 0x45) {
        i += 1;
        if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
            i += 1;
        }
        let mut exponent_digits = 0;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
            exponent_digits += 1;
        }
        if exponent_digits == 0 {
            return false;
        }
    }
    i == b.len()
}

// UTF-16 unit boundary to byte boundary, the index space of the haxe
// substring and substr rules. A bound that falls inside a
// surrogate pair moves to the far side: `from` advances past the pair,
// `to` retreats before it, so a Rust slice never splits a pair; the
// subset only produces code-point-aligned bounds, where every target
// agrees.
fn unit_index(s: &str, unit: u32, round_up: bool) -> usize {
    let mut u: u32 = 0;
    for (b, c) in s.char_indices() {
        if u >= unit {
            return b;
        }
        let w = u32::try_from(c.len_utf16()).unwrap_or(0);
        if u + w > unit {
            return if round_up { b + c.len_utf8() } else { b };
        }
        u += w;
    }
    s.len()
}

// String.indexOf with a start position (stdlib spec 15): the start and
// the returned index both count UTF-16 code units, matching the tiqian
// ABI. A negative start is treated as 0 (Haxe/JS semantics); a start
// past the last unit, or one that lands mid-surrogate (rounded up to
// the next char), yields -1. The match index converts back to units so
// the caller sees the same index space as the no-start find() form.
pub fn find_from(s: &str, needle: &str, start: i32) -> i32 {
    let start_unit = if start < 0 { 0u32 } else { u32::try_from(start).unwrap_or(u32::MAX) };
    let byte_start = unit_index(s, start_unit, true);
    let rest = &s[byte_start..];
    match rest.find(needle) {
        Some(byte_rel) => {
            let unit = byte_to_unit(s, byte_start + byte_rel);
            i32::try_from(unit).unwrap_or(-1)
        }
        None => -1,
    }
}

fn byte_to_unit(s: &str, byte: usize) -> u32 {
    let mut units = 0u32;
    for (b, c) in s.char_indices() {
        if b >= byte {
            break;
        }
        units += u32::try_from(c.len_utf16()).unwrap_or(0);
    }
    units
}
';

    /**
        UString and UStr newtype definitions for the Rust target's unit-based
        string storage (docs/specs/stdlib/10-unicode-string-access.md).
        UString is the owned form, UStr the borrowed slice, matching
        String/&str. Both Deref to [u16], so Index, len and slicing come
        from the slice. This replaces the compiled runtime.UString unit
        struct: the resident walk is folded into the ABI adapters below.
    **/
    public static final USTRING_TYPE_SOURCE = '
// Haxe String storage: owned UTF-16 code units, the Rust target\'s
// native string type. UString is the owned form, UStr is the borrowed
// slice form, matching the String/&str relationship. Both Deref to
// [u16], so s[i] reads a u16 unit, s.len() returns the unit count,
// and s[a..b] yields a &[u16] slice; extra Index impls are not needed.
//
// Conversions to Rust String (UTF-8) are explicit and named:
//   to_utf8_lossy() -> String     (always succeeds, replaces unpaired surrogates)
//   to_utf8()       -> Option<String> (None on unpaired surrogates)

use std::fmt;
use std::ops::Deref;
use std::sync::Arc;

pub const USTRING_INLINE_CAP: usize = 10;

#[derive(Clone)]
enum UStringRepr {
    Inline { len: u8, buf: [u16; USTRING_INLINE_CAP] },
    Static(&\'static [u16]),
    Heap(Arc<[u16]>),
}

pub type UStringFault = String;

#[derive(Clone)]
pub struct UString(UStringRepr);

const _: () = assert!(std::mem::size_of::<UString>() == 24);

impl Default for UString {
    #[inline]
    fn default() -> Self {
        Self::new()
    }
}

impl PartialEq for UString {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl Eq for UString {}

impl PartialOrd for UString {
    #[inline]
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for UString {
    #[inline]
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.as_slice().cmp(other.as_slice())
    }
}

impl std::hash::Hash for UString {
    #[inline]
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        self.as_slice().hash(state);
    }
}

#[derive(PartialEq, Eq, PartialOrd, Ord, Hash)]
#[repr(transparent)]
pub struct UStr([u16]);

impl UStr {
    /// The single unsafe core of the UTF-16 string view: reinterpret a
    /// &[u16] slice as &UStr with no copy, no allocation, no validity
    /// check. Every other &UStr construction funnels through here.
    ///
    /// # Safety
    /// UStr is #[repr(transparent)] over [u16], so both types share the
    /// same layout (a slice fat pointer: data address + unit count).
    /// The cast changes no bytes, the returned borrow has exactly the
    /// the lifetime of the input slice, and it aliases the same units. [u16]
    /// imposes no UTF-16 validity requirement, so empty slices, non-empty
    /// slices, and slices holding unpaired surrogate code units are all valid.
    /// This is the same layout argument std relies on for &str over [u8].
    #[inline]
    pub const fn from_slice(units: &[u16]) -> &UStr {
        unsafe { &*(units as *const [u16] as *const UStr) }
    }

    #[inline]
    pub fn new<S: AsRef<[u16]> + ?Sized>(s: &S) -> &UStr {
        Self::from_slice(s.as_ref())
    }

    #[inline]
    pub fn as_slice(&self) -> &[u16] {
        &self.0
    }

    pub fn to_ustring(&self) -> UString {
        UString::from_slice_units(&self.0)
    }

    pub fn to_utf8_lossy(&self) -> String {
        String::from_utf16_lossy(&self.0)
    }

    pub fn to_utf8(&self) -> Option<String> {
        String::from_utf16(&self.0).ok()
    }

    /// Unicode lowercase of the text (String.toLowerCase). Borrowed
    /// receivers (`&UStr`) and owned `UString` (through Deref) both reach
    /// here; the result is an owned Haxe String.
    pub fn to_lowercase(&self) -> UString {
        UString::from_str_utf16(&self.to_utf8_lossy().to_lowercase())
    }

    /// Unicode uppercase of the text (String.toUpperCase). Mirrors
    /// to_lowercase: borrowed receivers and owned UString (through
    /// Deref) both reach here; the result is an owned Haxe String.
    pub fn to_uppercase(&self) -> UString {
        UString::from_str_utf16(&self.to_utf8_lossy().to_uppercase())
    }

    /// The UTF-16 code units as an iterator (String.encodeUtf16). Mirrors
    /// the UString inherent method so `&UStr` receivers resolve too. Items
    /// are owned `u16`, matching the std String encode_utf16 item type.
    pub fn encode_utf16(&self) -> std::iter::Copied<std::slice::Iter<\'_, u16>> {
        self.0.iter().copied()
    }

    /// Trim Unicode whitespace from both ends (String.trim). Borrowed
    /// receivers and owned UString (through Deref) both reach here; the
    /// result is an owned Haxe String. The u16 domain needs its own
    /// whitespace table because char::from_u32 rejects surrogate code units.
    pub fn trim(&self) -> UString {
        let units = self.as_slice();
        let is_ws = |u: u16| -> bool {
            matches!(u, 0x09..=0x0D | 0x20 | 0x85 | 0xA0 | 0x1680
                | 0x2000..=0x200A | 0x2028 | 0x2029 | 0x202F | 0x205F
                | 0x3000 | 0xFEFF)
        };
        let mut start = 0;
        let mut end = units.len();
        while start < end && is_ws(units[start]) {
            start += 1;
        }
        while end > start && is_ws(units[end - 1]) {
            end -= 1;
        }
        UString::from_slice_units(&units[start..end])
    }

    /// Index of the last occurrence of needle in the unit domain
    /// (String.lastIndexOf). The scanner walks back over the haystack;
    /// starts_with keeps the comparison off a bare slice ==, which the
    /// emission pipeline rewrites (PIT-105).
    pub fn rfind(&self, needle: &UStr) -> Option<usize> {
        let hay = self.as_slice();
        let nee = needle.as_slice();
        if nee.len() > hay.len() {
            return None;
        }
        if nee.is_empty() {
            return Some(hay.len());
        }
        let mut i = hay.len() - nee.len();
        loop {
            if hay[i..].starts_with(nee) {
                return Some(i);
            }
            if i == 0 {
                return None;
            }
            i -= 1;
        }
    }

    /// UTF-8 bytes of the text for byte-oriented sinks such as file
    /// writes; unpaired surrogates degrade exactly like to_utf8_lossy.
    pub fn as_bytes(&self) -> Vec<u8> {
        self.to_utf8_lossy().into_bytes()
    }
}

impl UString {
    #[inline]
    pub const fn new() -> UString {
        UString(UStringRepr::Inline { len: 0, buf: [0u16; USTRING_INLINE_CAP] })
    }

    #[inline]
    pub const fn from_static(units: &\'static [u16]) -> UString {
        UString(UStringRepr::Static(units))
    }

    #[inline]
    pub fn as_slice(&self) -> &[u16] {
        match &self.0 {
            UStringRepr::Inline { len, buf } => &buf[..*len as usize],
            UStringRepr::Static(units) => units,
            UStringRepr::Heap(arc) => arc,
        }
    }

    #[inline]
    pub fn from_slice_units(units: &[u16]) -> UString {
        if units.len() <= USTRING_INLINE_CAP {
            let mut buf = [0u16; USTRING_INLINE_CAP];
            buf[..units.len()].copy_from_slice(units);
            UString(UStringRepr::Inline { len: units.len() as u8, buf })
        } else {
            UString(UStringRepr::Heap(Arc::from(units)))
        }
    }

    #[inline]
    pub fn from_utf16_vec(units: Vec<u16>) -> UString {
        if units.len() <= USTRING_INLINE_CAP {
            let mut buf = [0u16; USTRING_INLINE_CAP];
            buf[..units.len()].copy_from_slice(&units);
            UString(UStringRepr::Inline { len: units.len() as u8, buf })
        } else {
            UString(UStringRepr::Heap(Arc::from(units)))
        }
    }

    #[inline]
    pub fn from_str_utf16(s: &str) -> UString {
        if s.is_ascii() {
            let bytes = s.as_bytes();
            if bytes.len() <= USTRING_INLINE_CAP {
                let mut buf = [0u16; USTRING_INLINE_CAP];
                let mut i = 0usize;
                while i < bytes.len() {
                    buf[i] = bytes[i] as u16;
                    i += 1;
                }
                return UString(UStringRepr::Inline { len: bytes.len() as u8, buf });
            }
            struct AsciiUtf16<\'a> {
                bytes: std::slice::Iter<\'a, u8>,
            }
            impl<\'a> Iterator for AsciiUtf16<\'a> {
                type Item = u16;
                #[inline]
                fn next(&mut self) -> Option<u16> {
                    match self.bytes.next() {
                        Some(&b) => Some(b as u16),
                        None => None,
                    }
                }
                #[inline]
                fn size_hint(&self) -> (usize, Option<usize>) {
                    let len = self.bytes.len();
                    (len, Some(len))
                }
            }
            impl<\'a> ExactSizeIterator for AsciiUtf16<\'a> {}
            return UString(UStringRepr::Heap(Arc::<[u16]>::from_iter(AsciiUtf16 {
                bytes: bytes.iter(),
            })));
        }
        let mut buf = [0u16; USTRING_INLINE_CAP];
        let mut len = 0usize;
        let mut iter = s.encode_utf16();
        while let Some(u) = iter.next() {
            if len < USTRING_INLINE_CAP {
                buf[len] = u;
                len += 1;
            } else {
                let mut vec = Vec::with_capacity(len + 1 + s.len());
                vec.extend_from_slice(&buf[..len]);
                vec.push(u);
                vec.extend(iter);
                return UString(UStringRepr::Heap(Arc::from(vec)));
            }
        }
        UString(UStringRepr::Inline { len: len as u8, buf })
    }

    #[inline]
    pub fn as_ustr(&self) -> &UStr {
        UStr::from_slice(self.as_slice())
    }

    pub fn to_utf8_lossy(&self) -> String {
        String::from_utf16_lossy(self.as_slice())
    }

    pub fn to_utf8(&self) -> Option<String> {
        String::from_utf16(self.as_slice()).ok()
    }

    /// Concatenate multiple UTF-16 slices in a single allocation before
    /// freezing into immutable Arc<[u16]> storage.
    pub fn append_all(&mut self, parts: &[&[u16]]) {
        let mut add_len: usize = 0;
        for p in parts {
            add_len += p.len();
        }
        if add_len == 0 {
            return;
        }
        let cur = self.as_slice();
        let mut vec = Vec::with_capacity(cur.len() + add_len);
        vec.extend_from_slice(cur);
        for p in parts {
            vec.extend_from_slice(p);
        }
        self.0 = UStringRepr::Heap(Arc::from(vec));
    }

    /// Safe Rc weak-reference helper for breaking reference cycles without unsafe.
    #[inline]
    pub fn downgrade_rc<T>(rc: &std::rc::Rc<T>) -> std::rc::Weak<T> {
        std::rc::Rc::downgrade(rc)
    }

    fn append_units(&mut self, rhs: &[u16]) {
        if rhs.is_empty() {
            return;
        }
        match &mut self.0 {
            UStringRepr::Inline { len, buf } => {
                let cur = *len as usize;
                let total = cur + rhs.len();
                if total <= USTRING_INLINE_CAP {
                    buf[cur..total].copy_from_slice(rhs);
                    *len = total as u8;
                } else {
                    let mut vec = Vec::with_capacity(total);
                    vec.extend_from_slice(&buf[..cur]);
                    vec.extend_from_slice(rhs);
                    self.0 = UStringRepr::Heap(Arc::from(vec));
                }
            }
            UStringRepr::Static(units) => {
                let mut vec = Vec::with_capacity(units.len() + rhs.len());
                vec.extend_from_slice(units);
                vec.extend_from_slice(rhs);
                self.0 = UStringRepr::Heap(Arc::from(vec));
            }
            UStringRepr::Heap(arc) => {
                // Keep UString at 24 bytes (Send + Sync, zero unsafe) with immutable
                // Arc<[u16]> storage. Reserve exact capacity once before freezing;
                // hot loops should batch through append_all or std String builders.
                let mut vec = Vec::with_capacity(arc.len() + rhs.len());
                vec.extend_from_slice(arc);
                vec.extend_from_slice(rhs);
                *arc = Arc::from(vec);
            }
        }
    }
}

impl UString {
    /// UTF-16 units to an owned Haxe String, rejecting an unpaired
    /// surrogate the same way String::from_utf16 does (the Err payload is
    /// the unit index of the unpaired lead). (StringBufferFromUtf16)
    pub fn from_utf16(units: &[u16]) -> Result<UString, usize> {
        match String::from_utf16(units) {
            Ok(_) => Ok(UString::from_slice_units(units)),
            Err(_) => {
                // The declared Err payload is the unit index of the first
                // unpaired surrogate; String::from_utf16 wraps that detail
                // in FromUtf16Error, so rescan here to recover the index.
                let mut i = 0;
                while i < units.len() {
                    let u = units[i];
                    if u >= 0xD800 && u < 0xDC00 {
                        if i + 1 < units.len() && units[i + 1] >= 0xDC00 && units[i + 1] < 0xE000 {
                            i += 2;
                            continue;
                        }
                        return Err(i);
                    }
                    if u >= 0xDC00 && u < 0xE000 {
                        return Err(i);
                    }
                    i += 1;
                }
                Err(units.len())
            }
        }
    }
}

impl From<&str> for UString {
    #[inline]
    fn from(s: &str) -> UString {
        UString::from_str_utf16(s)
    }
}

impl From<&UStr> for UString {
    #[inline]
    fn from(s: &UStr) -> UString {
        UString::from_slice_units(s.as_slice())
    }
}

impl From<&String> for UString {
    #[inline]
    fn from(s: &String) -> UString {
        UString::from(s.as_str())
    }
}

impl Deref for UString {
    type Target = UStr;
    #[inline]
    fn deref(&self) -> &UStr {
        UStr::from_slice(self.as_slice())
    }
}

impl Deref for UStr {
    type Target = [u16];
    #[inline]
    fn deref(&self) -> &[u16] {
        self.as_slice()
    }
}

// Cross-form comparisons: business code compares a borrowed view with an
// owned value (and vice versa) in char and prefix checks; the same unit
// slice decides both directions.
impl PartialOrd<UString> for UStr {
    fn partial_cmp(&self, other: &UString) -> Option<std::cmp::Ordering> { self.as_slice().partial_cmp(other.as_slice()) }
}

impl PartialOrd<UStr> for UString {
    fn partial_cmp(&self, other: &UStr) -> Option<std::cmp::Ordering> { self.as_slice().partial_cmp(other.as_slice()) }
}

impl fmt::Display for UString {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "{}", String::from_utf16_lossy(self.as_slice()))
    }
}

impl fmt::Debug for UString {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "UString({:?})", String::from_utf16_lossy(self.as_slice()))
    }
}

impl fmt::Display for UStr {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "{}", String::from_utf16_lossy(&self.0))
    }
}

impl fmt::Debug for UStr {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "UStr({:?})", String::from_utf16_lossy(&self.0))
    }
}

impl PartialEq<UString> for &UStr {
    fn eq(&self, other: &UString) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl PartialEq<&UString> for UString {
    fn eq(&self, other: &&UString) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl PartialEq<UString> for &UString {
    fn eq(&self, other: &UString) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl PartialEq<&UStr> for UString {
    fn eq(&self, other: &&UStr) -> bool {
        self.as_slice() == other.as_slice()
    }
}

// Resident ABI wrappers (i32 domain) for internal runtime callers
// that compile through the std.UStringRT resident path.
impl UString {
    pub fn u_string_count(s: &UStr) -> i32 {
        i32::try_from(count(s)).unwrap_or(0)
    }
    pub fn u_string_at(s: &UStr, index: i32) -> Option<i32> {
        match at(s, u32::try_from(index).unwrap_or(0)) {
            Some(v) => Some(i32::try_from(v).unwrap_or(0)),
            None => None,
        }
    }
    pub fn u_string_slice(s: &UStr, from: i32, to: i32) -> UString {
        slice(s, from, to)
    }
    pub fn u_string_to_code_points(s: &UStr) -> Vec<i32> {
        let source = to_code_points(s);
        let mut out = Vec::with_capacity(source.len());
        let mut i = 0usize;
        while i < source.len() {
            out.push(i32::try_from(source[i]).unwrap_or(0));
            i += 1;
        }
        out
    }
    pub fn u_string_from_code_point(code: i32) -> UString {
        from_code_point(u32::try_from(code).unwrap_or(0))
    }
    pub fn u_string_from_code_points(codes: &Vec<i32>) -> UString {
        let mut inner = Vec::with_capacity(codes.len());
        for v in codes {
            inner.push(u32::try_from(*v).unwrap_or(0));
        }
        from_code_points(&inner)
    }
}

impl UString {
    /// The UTF-16 code units of this string. UString stores units natively,
    /// so this is the slice itself, with no re-encoding. (String.encodeUtf16)
    /// Items are owned `u16`, matching the std String encode_utf16 item type.
    pub fn encode_utf16(&self) -> std::iter::Copied<std::slice::Iter<\'_, u16>> {
        self.as_slice().iter().copied()
    }

    /// Number of Unicode scalar values in `s` as `i32`.
    #[inline]
    pub fn count(s: &UStr) -> i32 {
        count(s) as i32
    }

    /// Slice of `s` from scalar index `from` to `to` as `UString`.
    #[inline]
    pub fn slice(s: &UStr, from: i32, to: i32) -> UString {
        slice(s, from, to)
    }

    pub fn from_code_point(code: i32) -> Result<String, UStringFault> {
        let cu = u32::try_from(code).map_err(|_| "Invalid Unicode code point".to_string())?;
        let ch = char::from_u32(cu).ok_or_else(|| "Invalid Unicode code point".to_string())?;
        Ok(ch.to_string())
    }

    pub fn at(s: &UStr, index: i32) -> i32 {
        if index < 0 {
            return 0;
        }
        match s.as_slice().get(index as usize) { Some(&u) => u as i32, None => 0 }
    }
}

// String append (Haxe String += operand) accepts a borrowed Haxe string,
// a borrowed Rust str, and an owned std String.
impl std::ops::AddAssign<&UStr> for UString {
    fn add_assign(&mut self, rhs: &UStr) {
        self.append_units(rhs.as_slice());
    }
}
impl std::ops::AddAssign<&str> for UString {
    fn add_assign(&mut self, rhs: &str) {
        if rhs.is_empty() {
            return;
        }
        if let UStringRepr::Inline { len, buf } = &mut self.0 {
            let cur = *len as usize;
            let mut next = cur;
            let mut iter = rhs.encode_utf16();
            while let Some(u) = iter.next() {
                if next < USTRING_INLINE_CAP {
                    buf[next] = u;
                    next += 1;
                } else {
                    let mut vec = Vec::with_capacity(next + 1 + rhs.len());
                    vec.extend_from_slice(&buf[..next]);
                    vec.push(u);
                    vec.extend(iter);
                    self.0 = UStringRepr::Heap(Arc::from(vec));
                    return;
                }
            }
            *len = next as u8;
        } else if let UStringRepr::Static(units) = &self.0 {
            let mut vec = Vec::with_capacity(units.len() + rhs.len());
            vec.extend_from_slice(units);
            vec.extend(rhs.encode_utf16());
            self.0 = UStringRepr::Heap(Arc::from(vec));
        } else if let UStringRepr::Heap(arc) = &mut self.0 {
            let mut vec = Vec::with_capacity(arc.len() + rhs.len());
            vec.extend_from_slice(arc);
            vec.extend(rhs.encode_utf16());
            *arc = Arc::from(vec);
        }
    }
}
impl std::ops::AddAssign<&UString> for UString {
    fn add_assign(&mut self, rhs: &UString) {
        self.append_units(rhs.as_slice());
    }
}
impl std::ops::AddAssign<&String> for UString {
    fn add_assign(&mut self, rhs: &String) {
        *self += rhs.as_str();
    }
}
impl std::ops::AddAssign<String> for UString {
    fn add_assign(&mut self, rhs: String) {
        *self += rhs.as_str();
    }
}

// Cross-type comparison: a Haxe string compares against Rust str/String by
// UTF-16 unit sequence, the same order the unit-based storage defines.
impl PartialEq<UString> for UStr {
    fn eq(&self, other: &UString) -> bool {
        self.as_slice() == other.as_slice()
    }
}
impl PartialEq<UStr> for UString {
    fn eq(&self, other: &UStr) -> bool {
        self.as_slice() == other.as_slice()
    }
}
impl PartialEq<str> for UStr {
    fn eq(&self, other: &str) -> bool {
        self.0.iter().copied().eq(other.encode_utf16())
    }
}
impl PartialEq<UStr> for str {
    fn eq(&self, other: &UStr) -> bool {
        other == self
    }
}
impl PartialEq<String> for UStr {
    fn eq(&self, other: &String) -> bool {
        self == other.as_str()
    }
}
impl PartialEq<UStr> for String {
    fn eq(&self, other: &UStr) -> bool {
        other == self.as_str()
    }
}
';

    /**
        Business ABI adapters over UString/UStr: Int arguments arrive
        unsigned (u32) and results return u32. This is the unit-based
        rewrite of the original u_string adapters. slice, substring,
        and substr keep i32 bounds because negative bounds are part of
        their clamping rule.
    **/
    public static final USTRING_ABI_SOURCE_NEW = '
// Business ABI adapters: Int arguments arrive unsigned (u32), results
// return u32. slice, substring, and substr keep i32 bounds because
// negative bounds are part of their clamping rule.

pub fn count(s: &UStr) -> u32 {
    let mut i = 0u32;
    let units = s.as_slice();
    let mut pos = 0;
    while pos < units.len() {
        i += 1;
        let cu = units[pos] as u32;
        if cu >= 0xD800 && cu < 0xDC00 && pos + 1 < units.len() {
            let lo = units[pos + 1] as u32;
            if lo >= 0xDC00 && lo < 0xE000 {
                pos += 2;
                continue;
            }
        }
        pos += 1;
    }
    i
}

// The String.length member counts UTF-16 code units on every target
// (stdlib/15). With UStr storage in units, this is the slice length.
pub fn unit_count(s: &UStr) -> u32 {
    u32::try_from(s.as_slice().len()).unwrap_or(0)
}

// The single UTF-16 unit at `index` read from a precomputed unit vector,
// the O(1) form of String.charCodeAt.
pub fn unit_at_from(units: &[u16], index: u32) -> Option<u32> {
    match units.get(usize::try_from(index).unwrap_or(0)) {
        Some(u) => Some(u32::from(*u)),
        None => None,
    }
}

// The single UTF-16 unit at `index` as an owned one-unit UString, the
// O(1) form of String.charAt; an out-of-range index yields the empty
// string, matching charAt past the end.
pub fn char_at_from(units: &[u16], index: u32) -> UString {
    let i = usize::try_from(index).unwrap_or(0);
    if i < units.len() {
        UString::from_slice_units(&units[i..i + 1])
    } else {
        UString::new()
    }
}

// The code-point read that std.UString.at lowers to: the index counts
// characters and the value is one code point, so a surrogate pair
// occupies one address and yields its combined code point.
pub fn at(s: &UStr, index: u32) -> Option<u32> {
    let mut remaining = index;
    let units = s.as_slice();
    let mut pos = 0;
    while pos < units.len() {
        if remaining == 0 {
            let cu = units[pos] as u32;
            if cu >= 0xD800 && cu < 0xDC00 && pos + 1 < units.len() {
                let lo = units[pos + 1] as u32;
                if lo >= 0xDC00 && lo < 0xE000 {
                    return Some(((cu - 0xD800) << 10 | (lo - 0xDC00)) + 0x10000);
                }
            }
            return Some(cu);
        }
        remaining -= 1;
        let cu = units[pos] as u32;
        if cu >= 0xD800 && cu < 0xDC00 && pos + 1 < units.len() {
            let lo = units[pos + 1] as u32;
            if lo >= 0xDC00 && lo < 0xE000 {
                pos += 2;
                continue;
            }
        }
        pos += 1;
    }
    None
}

// The unit read that String.charCodeAt lowers to (stdlib spec 15): the
// index counts UTF-16 code units, so each half of a surrogate pair
// carries its own address and the value is the unit, never the combined
// code point.
pub fn unit_at(s: &UStr, index: u32) -> Option<u32> {
    match s.as_slice().get(usize::try_from(index).unwrap_or(0)) {
        Some(u) => Some(u32::from(*u)),
        None => None,
    }
}

pub fn split(s: &UStr, separator: &UStr) -> Vec<UString> {
    let source = s.as_slice();
    let needle = separator.as_slice();
    if needle.is_empty() {
        let mut out = Vec::new();
        for unit in source {
            out.push(UString::from_slice_units(&[*unit]));
        }
        return out;
    }
    let mut out = Vec::new();
    let mut start = 0usize;
    let mut cursor = 0usize;
    while cursor + needle.len() <= source.len() {
        if &source[cursor..cursor + needle.len()] == needle {
            out.push(UString::from_slice_units(&source[start..cursor]));
            cursor += needle.len();
            start = cursor;
        } else {
            cursor += 1;
        }
    }
    out.push(UString::from_slice_units(&source[start..]));
    out
}

pub fn slice(s: &UStr, from: i32, to: i32) -> UString {
    let total = count(s);
    let mut start = if from < 0 { 0u32 } else { u32::try_from(from).unwrap_or(0) };
    if start > total {
        start = total;
    }
    let mut stop = u32::try_from(to).unwrap_or(0);
    if stop > total {
        stop = total;
    }
    if to < 0 {
        stop = 0u32;
    }
    if start >= stop {
        return UString::new();
    }
    let mut ordinal = 0u32;
    let mut start_cursor = 0usize;
    let mut cursor = 0usize;
    let units = s.as_slice();
    while ordinal < stop {
        if ordinal == start {
            start_cursor = cursor;
        }
        ordinal += 1;
        let cu = units[cursor] as u32;
        if cu >= 0xD800 && cu < 0xDC00 && cursor + 1 < units.len() {
            let lo = units[cursor + 1] as u32;
            if lo >= 0xDC00 && lo < 0xE000 {
                cursor += 2;
                continue;
            }
        }
        cursor += 1;
    }
    UString::from_slice_units(&s.as_slice()[start_cursor..cursor])
}

pub fn to_code_points(s: &UStr) -> Vec<u32> {
    let mut out = Vec::new();
    let units = s.as_slice();
    let mut pos = 0;
    while pos < units.len() {
        let cu = units[pos] as u32;
        if cu >= 0xD800 && cu < 0xDC00 && pos + 1 < units.len() {
            let lo = units[pos + 1] as u32;
            if lo >= 0xDC00 && lo < 0xE000 {
                out.push(((cu - 0xD800) << 10 | (lo - 0xDC00)) + 0x10000);
                pos += 2;
                continue;
            }
        }
        out.push(cu);
        pos += 1;
    }
    out
}

/// Raw UTF-16 units to an owned Haxe String, with no validity check: a
/// lone surrogate stays an unpaired unit, exactly as Haxe/JS strings
/// carry it. (UStringFromUnits)
pub fn from_units(units: &[u16]) -> UString {
    UString::from_slice_units(units)
}

pub fn from_code_point(code: u32) -> UString {
    if code <= 0xFFFF {
        UString::from_slice_units(&[code as u16])
    } else if code <= 0x10FFFF {
        let adjusted = code - 0x10000;
        UString::from_slice_units(&[(0xD800 | (adjusted >> 10)) as u16, (0xDC00 | (adjusted & 0x3FF)) as u16])
    } else {
        UString::from_slice_units(&[0x003F]) // replacement character
    }
}

pub fn from_code_points(codes: &Vec<u32>) -> UString {
    if codes.len() <= USTRING_INLINE_CAP / 2 {
        let mut buf = [0u16; USTRING_INLINE_CAP];
        let mut len = 0usize;
        for code in codes {
            if *code <= 0xFFFF {
                buf[len] = *code as u16;
                len += 1;
            } else if *code <= 0x10FFFF {
                let adjusted = code - 0x10000;
                buf[len] = (0xD800 | (adjusted >> 10)) as u16;
                buf[len + 1] = (0xDC00 | (adjusted & 0x3FF)) as u16;
                len += 2;
            } else {
                buf[len] = 0x003F;
                len += 1;
            }
        }
        return UString::from_slice_units(&buf[..len]);
    }
    let mut units = Vec::with_capacity(codes.len());
    for code in codes {
        if *code <= 0xFFFF {
            units.push(*code as u16);
        } else if *code <= 0x10FFFF {
            let adjusted = code - 0x10000;
            units.push((0xD800 | (adjusted >> 10)) as u16);
            units.push((0xDC00 | (adjusted & 0x3FF)) as u16);
        } else {
            units.push(0x003F);
        }
    }
    UString::from_utf16_vec(units)
}

// substring keeps i32 bounds for the same clamping reason as slice:
// negative bounds are part of the haxe substring rule.
pub fn substring(s: &UStr, from: i32, to: i32) -> UString {
    let units = s.as_slice();
    let len = units.len() as u32;
    let mut start = if from < 0 { 0u32 } else { u32::try_from(from).unwrap_or(0) };
    let mut end = if to < 0 { 0u32 } else { u32::try_from(to).unwrap_or(0) };
    if start > end {
        let tmp = start;
        start = end;
        end = tmp;
    }
    if start >= len {
        return UString::new();
    }
    if end > len {
        end = len;
    }
    UString::from_slice_units(&units[start as usize..end as usize])
}

pub fn substring_from(s: &UStr, from: i32) -> UString {
    let units = s.as_slice();
    let start = if from < 0 { 0u32 } else { u32::try_from(from).unwrap_or(0) };
    if start as usize >= units.len() {
        return UString::new();
    }
    UString::from_slice_units(&units[start as usize..])
}

// substr: pos and len count units per the std rule.
// A negative pos counts from the end; a negative len returns empty.
pub fn substr(s: &UStr, pos: i32, len: Option<i32>) -> UString {
    match len {
        Some(l) if l < 0 => return UString::new(),
        _ => {}
    }
    let units = s.as_slice();
    let total = i64::try_from(units.len()).unwrap_or(0);
    let start = if pos < 0 {
        let back = i64::from(pos).saturating_neg();
        if total > back { total - back } else { 0 }
    } else {
        if i64::from(pos) > total { total } else { i64::from(pos) }
    };
    let end = match len {
        None => total,
        Some(l) => {
            let raw = start + i64::from(l);
            if raw > total { total } else { raw }
        }
    };
    if start >= end {
        return UString::new();
    }
    UString::from_slice_units(&units[start as usize..end as usize])
}

// Haxe Std.parseFloat lowers here.
pub fn parse_f64(s: &UStr) -> f64 {
    let t = s.to_utf8_lossy();
    let t2 = trim_fixed(&t);
    if !valid_decimal_token(t2.as_bytes()) {
        return f64::NAN;
    }
    // parse_f64 keeps the protocol f64 width even under the f32 build;
    // parse_f32 is the separate TiqianFloat-width edge.
    t2.parse::<f64>().unwrap_or(f64::NAN)
}

pub fn parse_f32(s: &UStr) -> f32 {
    let t = s.to_utf8_lossy();
    let t2 = trim_fixed(&t);
    if !valid_decimal_token(t2.as_bytes()) {
        return f32::NAN;
    }
    t2.parse::<f32>().unwrap_or(f32::NAN)
}

// Haxe Std.parseInt lowers here.
pub fn parse_i32(s: &UStr) -> Option<i32> {
    let t = s.to_utf8_lossy();
    let t2 = trim_fixed(&t);
    let b = t2.as_bytes();
    let mut i = 0;
    let negative = i < b.len() && b[i] == 0x2D;
    if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
        i += 1;
    }
    let hexadecimal = i + 1 < b.len() && b[i] == 0x30 && (b[i + 1] == 0x78 || b[i + 1] == 0x58);
    if hexadecimal {
        i += 2;
    }
    let start = i;
    while i < b.len() {
        let matched = if hexadecimal { b[i].is_ascii_hexdigit() } else { b[i].is_ascii_digit() };
        if !matched {
            break;
        }
        i += 1;
    }
    if i == start || i != b.len() {
        return None;
    }
    let radix = if hexadecimal { 16u32 } else { 10u32 };
    let magnitude = match u32::from_str_radix(&t2[start..], radix) {
        Ok(value) => value,
        Err(_) => return None,
    };
    let signed = if negative { -i64::from(magnitude) } else { i64::from(magnitude) };
    i32::try_from(signed).ok()
}

// std.Process.args() lowers here (stdlib/17): the host arguments after
// the program name, each as a UString, collected with an index loop.
pub fn args_from_host() -> Vec<UString> {
    let mut raw = std::env::args();
    raw.next();
    let mut out = Vec::new();
    while let Some(argument) = raw.next() {
        out.push(UString::from(argument.as_str()));
    }
    out
}

// The whitespace set of the Haxe scanners.
fn trim_fixed(s: &str) -> &str {
    s.trim_matches(|c: char| c == \' \' || matches!(c, \'\\t\'..=\'\\r\'))
}

fn valid_decimal_token(b: &[u8]) -> bool {
    let mut i = 0;
    if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
        i += 1;
    }
    let mut digits = 0;
    while i < b.len() && b[i].is_ascii_digit() {
        i += 1;
        digits += 1;
    }
    if i < b.len() && b[i] == 0x2E {
        i += 1;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
            digits += 1;
        }
    } else if digits == 0 {
        return false;
    }
    if digits == 0 {
        return false;
    }
    if i < b.len() && (b[i] == 0x65 || b[i] == 0x45) {
        i += 1;
        if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
            i += 1;
        }
        let mut exponent_digits = 0;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
            exponent_digits += 1;
        }
        if exponent_digits == 0 {
            return false;
        }
    }
    i == b.len()
}

// String.indexOf with a start position (stdlib spec 15): the start and
// the returned index both count UTF-16 code units.
pub fn find_from(s: &UStr, needle: &UStr, start: i32) -> i32 {
    let units = s.as_slice();
    let n = needle.as_slice();
    let start_unit = if start < 0 { 0u32 } else { u32::try_from(start).unwrap_or(u32::MAX) };
    let begin = usize::try_from(start_unit).unwrap_or(units.len());
    if begin >= units.len() {
        return -1;
    }
    let rest = &units[begin..];
    // naive search
    if n.is_empty() {
        return i32::try_from(start_unit).unwrap_or(-1);
    }
    if rest.len() >= n.len() {
        for i in 0..=(rest.len() - n.len()) {
            if &rest[i..i + n.len()] == n {
                return i32::try_from(u32::try_from(begin + i).unwrap_or(0)).unwrap_or(-1);
            }
        }
    }
    -1
}

#[cfg(test)]
mod ustr_safety_tests {
    use super::*;
    use std::mem::{align_of, size_of};

    #[test]
    fn from_slice_is_zero_copy() {
        let units = [0x68u16, 0x69u16, 0x21u16];
        let slice: &[u16] = &units;
        let view = UStr::from_slice(slice);
        assert_eq!(view.as_slice().as_ptr(), slice.as_ptr());
        assert_eq!(view.as_slice().len(), slice.len());
    }

    #[test]
    fn layout_matches_u16_slice_fat_pointer() {
        assert_eq!(size_of::<&UStr>(), size_of::<&[u16]>());
        assert_eq!(align_of::<&UStr>(), align_of::<&[u16]>());
    }

    #[test]
    fn empty_slice_roundtrips() {
        let empty = UStr::from_slice(&[]);
        assert!(empty.as_slice().is_empty());
        assert_eq!(empty.to_ustring(), UString::new());
    }

    #[test]
    fn surrogate_pair_roundtrips_through_utf8() {
        // U+1F600 GRINNING FACE = surrogate pair D83D DE00 (UTF-8 F0 9F 98 80).
        let units = [0xD83Du16, 0xDE00u16];
        let view = UStr::from_slice(&units);
        assert_eq!(view.as_slice(), &units[..]);
        assert_eq!(view.to_utf8().as_deref(), Some("\u{1F600}"));
    }

    #[test]
    fn const_static_survives_the_whole_program() {
        const KEY: &UStr = UStr::from_slice(&[0x41u16, 0x42u16]);
        assert_eq!(KEY.as_slice(), &[0x41, 0x42]);
    }

    #[test]
    fn new_and_from_slice_agree() {
        let units = [0x66u16, 0x69u16, 0x6cu16, 0x65u16];
        assert_eq!(UStr::new(&units), UStr::from_slice(&units));
    }

    #[test]
    fn ustring_size_and_send_sync() {
        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<UString>();
        assert_eq!(size_of::<UString>(), 24);
    }

    #[test]
    fn ustring_inline_and_heap_roundtrip_eq_ord_hash() {
        use std::collections::hash_map::DefaultHasher;
        use std::hash::{Hash, Hasher};

        fn hash_of<T: Hash>(value: &T) -> u64 {
            let mut h = DefaultHasher::new();
            value.hash(&mut h);
            h.finish()
        }

        let cases = [0usize, 1, 10, 11, 100];
        for n in cases {
            let mut units: Vec<u16> = Vec::with_capacity(n);
            for i in 0..n {
                units.push(0x41u16 + (i as u16 % 26));
            }
            let s = from_units(&units);
            assert_eq!(s.as_slice(), &units[..]);
            assert_eq!(s.len(), n);
            assert_eq!(s.to_ustring(), s);
            assert_eq!(hash_of(&s), hash_of(&s.as_ustr()));

            let cloned = s.clone();
            assert_eq!(cloned, s);
            if n > USTRING_INLINE_CAP {
                assert_eq!(cloned.as_slice().as_ptr(), s.as_slice().as_ptr());
            }

            let utf8: String = String::from_utf16(&units).unwrap_or_default();
            let from_str_val = UString::from(utf8.as_str());
            assert_eq!(from_str_val, s);
            assert_eq!(from_str_val.as_ustr(), utf8.as_str());
            assert_eq!(hash_of(&from_str_val), hash_of(&s));
        }

        let mut a = UString::from("12345678");
        a += "90";
        assert_eq!(a.len(), 10);
        assert!(matches!(a.0, UStringRepr::Inline { .. }));
        a += "!";
        assert_eq!(a.len(), 11);
        assert!(matches!(a.0, UStringRepr::Heap(_)));
        assert_eq!(a.to_utf8_lossy(), "1234567890!");

        let mut b = UString::from("12345678");
        b += UString::from("90!").as_ustr();
        assert_eq!(a, b);
        assert_eq!(a.cmp(&UString::from("1234567890")), std::cmp::Ordering::Greater);
        assert_eq!(UString::from("abc").cmp(&UString::from("abcdefghijk")), std::cmp::Ordering::Less);
    }

    #[test]
    fn ustring_static_repr_safety_and_growth() {
        use std::collections::hash_map::DefaultHasher;
        use std::hash::{Hash, Hasher};

        fn hash_of<T: Hash>(value: &T) -> u64 {
            let mut h = DefaultHasher::new();
            value.hash(&mut h);
            h.finish()
        }

        const UNITS: &[u16] = &[
            0x0048, 0x0065, 0x006C, 0x006C, 0x006F, 0x0057, 0x006F, 0x0072,
            0x006C, 0x0064, 0x0021, 0x0021,
        ];
        let s = UString::from_static(UNITS);
        assert!(matches!(s.0, UStringRepr::Static(_)));
        let cloned = s.clone();
        assert!(matches!(cloned.0, UStringRepr::Static(_)));
        let owned = UString::from("HelloWorld!!");
        assert_eq!(s, owned);
        assert_eq!(s.cmp(&owned), std::cmp::Ordering::Equal);
        assert_eq!(hash_of(&s), hash_of(&owned));
        assert_eq!(s.to_utf8_lossy(), "HelloWorld!!");

        let mut grown = s;
        grown += "++";
        assert!(matches!(grown.0, UStringRepr::Heap(_)));
        assert_eq!(grown.to_utf8_lossy(), "HelloWorld!!++");
        assert_eq!(cloned.to_utf8_lossy(), "HelloWorld!!");

        let mut grown_units = UString::from_static(UNITS);
        grown_units += UString::from("??").as_ustr();
        assert!(matches!(grown_units.0, UStringRepr::Heap(_)));
        assert_eq!(grown_units.to_utf8_lossy(), "HelloWorld!!??");
    }

    #[test]
    fn ustring_surrogates_and_slicing() {
        let emoji = from_code_point(0x1F600);
        assert_eq!(emoji.len(), 2);
        assert_eq!(emoji.to_utf8(), Some("\u{1F600}".to_string()));
        assert_eq!(count(emoji.as_ustr()), 1);

        let long = UString::from("abcdefghijklmno");
        assert_eq!(slice(long.as_ustr(), 2, 7).to_utf8_lossy(), "cdefg");
        assert_eq!(substring(long.as_ustr(), 10, 15).to_utf8_lossy(), "klmno");
        assert_eq!(substr(long.as_ustr(), -3, None).to_utf8_lossy(), "mno");

        let bad = [0x0041u16, 0xD800u16, 0x0042u16];
        assert_eq!(UString::from_utf16(&bad), Err(1));
        assert_eq!(from_units(&bad).as_slice(), &bad[..]);
    }
}
';

    /**
        Hand-written immutable SortedMapTable / SortedSetTable runtime for
        runtime.SortedTable in sorted_table.rs:
        - Keys and values are stored in `Rc<[K]>` / `Rc<[V]>` so `clone()` is
          O(1) with zero Vec allocations.
        - `locate`, builder `get`, and builder `build` merge-sort compare by
          reference without cloning keys on every step.
    **/
    public static final SORTED_TABLE_SOURCE = '
use crate::runtime::u_string::UStr;
use crate::runtime::u_string::UString;
use std::cell::RefCell;
use std::rc::Rc;

#[derive(Clone, Copy)]
pub struct SortedTable;

impl SortedTable {
    #[inline]
    pub fn sorted_table_compare_ints(a: i32, b: i32) -> i32 {
        if a < b {
            -1
        } else if a > b {
            1
        } else {
            0
        }
    }

    #[inline]
    pub fn sorted_table_compare_strings(a: &UStr, b: &UStr) -> i32 {
        let ua = a.as_slice();
        let ub = b.as_slice();
        let end = ua.len().min(ub.len());
        let mut i = 0usize;
        while i < end {
            let ca = ua[i];
            let cb = ub[i];
            if ca != cb {
                return if ca < cb { -1 } else { 1 };
            }
            i += 1;
        }
        if ua.len() < ub.len() {
            -1
        } else if ua.len() > ub.len() {
            1
        } else {
            0
        }
    }

    #[inline]
    pub fn sorted_table_compare_rust_str(a: &String, b: &String) -> i32 {
        match sorted_table_utf16_cmp(a, b) {
            std::cmp::Ordering::Less => -1,
            std::cmp::Ordering::Equal => 0,
            std::cmp::Ordering::Greater => 1,
        }
    }

    #[inline]
    pub fn compare_strings(a: &UStr, b: &UStr) -> i32 {
        Self::sorted_table_compare_strings(a, b)
    }

    pub fn sorted_table_map_builder<K: Clone, V: Clone>(compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> SortedMapTableBuilder<K, V> {
        SortedMapTableBuilder::<K, V>::new(Vec::new(), Vec::new(), compare)
    }

    pub fn sorted_table_set_builder<K: Clone>(compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> SortedSetTableBuilder<K> {
        SortedSetTableBuilder::<K>::new(Vec::new(), compare)
    }
}

pub enum SortedCompare<K> {
    Fn(fn(&K, &K) -> i32),
    Dyn(Rc<RefCell<dyn FnMut(&K, &K) -> i32>>),
}

impl<K> Clone for SortedCompare<K> {
    #[inline]
    fn clone(&self) -> Self {
        match self {
            Self::Fn(f) => Self::Fn(*f),
            Self::Dyn(c) => Self::Dyn(Rc::clone(c)),
        }
    }
}

#[inline]
fn sorted_table_utf16_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    if a.is_ascii() && b.is_ascii() {
        return a.cmp(b);
    }
    a.encode_utf16().cmp(b.encode_utf16())
}

#[inline]
fn sorted_table_ord_compare<K: Ord + \'static>(a: &K, b: &K) -> i32 {
    if std::any::TypeId::of::<K>() == std::any::TypeId::of::<String>() {
        let a_any: &dyn std::any::Any = a;
        let b_any: &dyn std::any::Any = b;
        if let (Some(sa), Some(sb)) = (a_any.downcast_ref::<String>(), b_any.downcast_ref::<String>()) {
            return match sorted_table_utf16_cmp(sa, sb) {
                std::cmp::Ordering::Less => -1,
                std::cmp::Ordering::Equal => 0,
                std::cmp::Ordering::Greater => 1,
            };
        }
    }
    match a.cmp(b) {
        std::cmp::Ordering::Less => -1,
        std::cmp::Ordering::Equal => 0,
        std::cmp::Ordering::Greater => 1,
    }
}

pub struct SortedMapTable<K, V> {
    pub keys: Option<Rc<[K]>>,
    pub values: Option<Rc<[V]>>,
    pub compare: SortedCompare<K>,
}

impl<K, V> SortedMapTable<K, V> {
    #[inline]
    pub fn keys_slice(&self) -> &[K] {
        match &self.keys {
            Some(k) => k,
            None => &[],
        }
    }

    #[inline]
    pub fn values_slice(&self) -> &[V] {
        match &self.values {
            Some(v) => v,
            None => &[],
        }
    }
}

impl<K, V> Clone for SortedMapTable<K, V> {
    #[inline]
    fn clone(&self) -> Self {
        Self {
            keys: match &self.keys { Some(k) => Some(Rc::clone(k)), None => None },
            values: match &self.values { Some(v) => Some(Rc::clone(v)), None => None },
            compare: self.compare.clone(),
        }
    }
}

impl<K: PartialEq, V: PartialEq> PartialEq for SortedMapTable<K, V> {
    fn eq(&self, other: &Self) -> bool {
        self.keys_slice() == other.keys_slice() && self.values_slice() == other.values_slice()
    }
}
impl<K: Eq, V: Eq> Eq for SortedMapTable<K, V> {}
impl<K: std::fmt::Debug, V: std::fmt::Debug> std::fmt::Debug for SortedMapTable<K, V> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        f.debug_map().entries(self.keys_slice().iter().zip(self.values_slice().iter())).finish()
    }
}
impl<K: std::fmt::Display, V: std::fmt::Display> std::fmt::Display for SortedMapTable<K, V> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        let keys = self.keys_slice();
        let values = self.values_slice();
        f.write_str("{")?;
        for i in 0..keys.len() {
            if i > 0 { f.write_str(", ")?; }
            write!(f, "{}={}", keys[i], values[i])?;
        }
        f.write_str("}")
    }
}
impl<K: core::hash::Hash, V: core::hash::Hash> core::hash::Hash for SortedMapTable<K, V> {
    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {
        self.keys_slice().hash(state);
        self.values_slice().hash(state);
    }
}

impl<K: Clone + Ord + \'static, V: Clone> SortedMapTable<K, V> {
    pub fn builder() -> SortedMapTableBuilder<K, V> {
        SortedMapTableBuilder {
            keys: None,
            values: None,
            compare: SortedCompare::Fn(sorted_table_ord_compare::<K>),
        }
    }
}

impl<K: Clone + Ord + \'static, V: Clone> Default for SortedMapTable<K, V> {
    fn default() -> Self {
        Self {
            keys: None,
            values: None,
            compare: SortedCompare::Fn(sorted_table_ord_compare::<K>),
        }
    }
}

impl<K: Clone, V: Clone> SortedMapTable<K, V> {
    pub fn new(keys: Vec<K>, values: Vec<V>, compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> Self {
        if keys.is_empty() {
            return Self {
                keys: None,
                values: None,
                compare: SortedCompare::Dyn(compare),
            };
        }
        Self {
            keys: Some(Rc::from(keys)),
            values: Some(Rc::from(values)),
            compare: SortedCompare::Dyn(compare),
        }
    }

    #[inline]
    pub fn get(&self, key: &K) -> Option<V> {
        let index = self.locate(key);
        if index < 0 {
            return None;
        }
        Some(self.values_slice()[usize::try_from(index).unwrap_or(0)].clone())
    }

    #[inline]
    pub fn get_ref(&self, key: &K) -> Option<&V> {
        let index = self.locate(key);
        if index < 0 {
            return None;
        }
        Some(&self.values_slice()[usize::try_from(index).unwrap_or(0)])
    }

    #[inline]
    pub fn has(&self, key: &K) -> bool {
        self.locate(key) >= 0
    }

    #[inline]
    pub fn size(&self) -> i32 {
        i32::from_ne_bytes(u32::try_from(self.keys_slice().len() & 4294967295).unwrap_or(0).to_ne_bytes())
    }

    #[inline]
    pub fn key_at(&self, index: i32) -> K {
        self.keys_slice()[usize::try_from(index).unwrap_or(0)].clone()
    }

    #[inline]
    pub fn value_at(&self, index: i32) -> V {
        self.values_slice()[usize::try_from(index).unwrap_or(0)].clone()
    }

    #[inline]
    fn locate(&self, key: &K) -> i32 {
        let keys = self.keys_slice();
        let mut low = 0usize;
        let mut high = keys.len();
        if high == 0 {
            return -1;
        }
        match &self.compare {
            SortedCompare::Fn(f) => {
                while low < high {
                    let mid = low + ((high - low) >> 1);
                    let order = f(&keys[mid], key);
                    if order < 0 {
                        low = mid + 1;
                    } else if order > 0 {
                        high = mid;
                    } else {
                        return i32::try_from(mid).unwrap_or(-1);
                    }
                }
            }
            SortedCompare::Dyn(c) => {
                let mut cmp = c.borrow_mut();
                while low < high {
                    let mid = low + ((high - low) >> 1);
                    let order = cmp(&keys[mid], key);
                    if order < 0 {
                        low = mid + 1;
                    } else if order > 0 {
                        high = mid;
                    } else {
                        return i32::try_from(mid).unwrap_or(-1);
                    }
                }
            }
        }
        -1
    }
}

impl<V: Clone> SortedMapTable<String, V> {
    #[inline]
    pub fn get_str(&self, key: &str) -> Option<V> {
        let index = self.locate_str(key);
        if index < 0 {
            return None;
        }
        Some(self.values_slice()[usize::try_from(index).unwrap_or(0)].clone())
    }

    #[inline]
    pub fn has_str(&self, key: &str) -> bool {
        self.locate_str(key) >= 0
    }

    #[inline]
    fn locate_str(&self, key: &str) -> i32 {
        match self.keys_slice().binary_search_by(|k| sorted_table_utf16_cmp(k, key)) {
            Ok(i) => i32::try_from(i).unwrap_or(-1),
            Err(_) => -1,
        }
    }
}

impl<K: Clone + std::fmt::Display, V: Clone + std::fmt::Display> SortedMapTable<K, V> {
    pub fn to_string(&self) -> String {
        let keys = self.keys_slice();
        let values = self.values_slice();
        let mut out = String::from("{");
        let mut i = 0usize;
        while i < keys.len() {
            if i > 0 {
                out.push_str(", ");
            }
            out.push_str(&format!("{}={}", &keys[i], &values[i]));
            i += 1;
        }
        out.push_str("}");
        out
    }
}

pub fn fmt_sorted_map_slice<K: std::fmt::Display, V: std::fmt::Display>(m: &SortedMapTable<K, Vec<V>>) -> String {
    let keys = m.keys_slice();
    let values = m.values_slice();
    let mut out = String::from("{");
    let mut i = 0usize;
    while i < keys.len() {
        if i > 0 { out.push_str(", "); }
        let mut vs = String::from("[");
        for (j, v) in values[i].iter().enumerate() {
            if j > 0 { vs.push_str(", "); }
            vs.push_str(&v.to_string());
        }
        vs.push(\']\');
        out.push_str(&format!("{}={}", keys[i], vs));
        i += 1;
    }
    out.push(\'}\');
    out
}

impl<K: Clone + PartialEq, V: Clone + PartialEq> SortedMapTable<K, V> {
    pub fn content_equals(&self, other: SortedMapTable<K, V>) -> bool {
        let lk = self.keys_slice();
        let rk = other.keys_slice();
        if lk.len() != rk.len() {
            return false;
        }
        lk == rk && self.values_slice() == other.values_slice()
    }
}

pub struct SortedMapTableBuilder<K, V> {
    pub keys: Option<Rc<RefCell<Vec<K>>>>,
    pub values: Option<Rc<RefCell<Vec<V>>>>,
    pub compare: SortedCompare<K>,
}

impl<K: std::fmt::Debug, V: std::fmt::Debug> std::fmt::Debug for SortedMapTableBuilder<K, V> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        f.debug_struct("SortedMapTableBuilder")
            .field("keys", &self.keys)
            .field("values", &self.values)
            .finish()
    }
}

impl<K: Clone, V: Clone> Clone for SortedMapTableBuilder<K, V> {
    fn clone(&self) -> Self {
        Self {
            keys: match &self.keys {
                Some(k) => Some(Rc::clone(k)),
                None => None,
            },
            values: match &self.values {
                Some(v) => Some(Rc::clone(v)),
                None => None,
            },
            compare: self.compare.clone(),
        }
    }
}

impl<K: Clone, V: Clone> SortedMapTableBuilder<K, V> {
    pub fn new(keys: Vec<K>, values: Vec<V>, compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> Self {
        if keys.is_empty() && values.is_empty() {
            Self {
                keys: None,
                values: None,
                compare: SortedCompare::Dyn(compare),
            }
        } else {
            Self {
                keys: Some(Rc::new(RefCell::new(keys))),
                values: Some(Rc::new(RefCell::new(values))),
                compare: SortedCompare::Dyn(compare),
            }
        }
    }

    pub fn put(&mut self, key: &K, value: &V) {
        if let (Some(keys_rc), Some(values_rc)) = (&self.keys, &self.values) {
            let mut keys = keys_rc.borrow_mut();
            let len = keys.len();
            if len > 0 {
                let mut found: Option<usize> = None;
                let scan_start = if len <= 16 { 0 } else { len - 1 };
                match &self.compare {
                    SortedCompare::Fn(f) => {
                        let mut index = len;
                        while index > scan_start {
                            index -= 1;
                            if f(&keys[index], key) == 0 {
                                found = Some(index);
                                break;
                            }
                        }
                    }
                    SortedCompare::Dyn(c) => {
                        let mut cmp = c.borrow_mut();
                        let mut index = len;
                        while index > scan_start {
                            index -= 1;
                            if cmp(&keys[index], key) == 0 {
                                found = Some(index);
                                break;
                            }
                        }
                    }
                }
                if let Some(index) = found {
                    values_rc.borrow_mut()[index] = (*value).clone();
                    return;
                }
            }
            keys.push((*key).clone());
            values_rc.borrow_mut().push((*value).clone());
            return;
        }
        self.keys
            .get_or_insert_with(|| Rc::new(RefCell::new(Vec::new())))
            .borrow_mut()
            .push((*key).clone());
        self.values
            .get_or_insert_with(|| Rc::new(RefCell::new(Vec::new())))
            .borrow_mut()
            .push((*value).clone());
    }

    #[inline]
    pub fn reserve(&mut self, additional: usize) {
        if additional == 0 {
            return;
        }
        self.keys
            .get_or_insert_with(|| Rc::new(RefCell::new(Vec::new())))
            .borrow_mut()
            .reserve(additional);
        self.values
            .get_or_insert_with(|| Rc::new(RefCell::new(Vec::new())))
            .borrow_mut()
            .reserve(additional);
    }

    pub fn get(&self, key: &K) -> Option<V> {
        let (Some(keys_rc), Some(values_rc)) = (&self.keys, &self.values) else {
            return None;
        };
        let keys = keys_rc.borrow();
        let values = values_rc.borrow();
        let mut index = keys.len();
        match &self.compare {
            SortedCompare::Fn(f) => {
                while index > 0 {
                    index -= 1;
                    if f(&keys[index], key) == 0 {
                        return Some(values[index].clone());
                    }
                }
            }
            SortedCompare::Dyn(c) => {
                let mut cmp = c.borrow_mut();
                while index > 0 {
                    index -= 1;
                    if cmp(&keys[index], key) == 0 {
                        return Some(values[index].clone());
                    }
                }
            }
        }
        None
    }

    pub fn build(&self) -> SortedMapTable<K, V> {
        let (Some(keys_rc), Some(values_rc)) = (&self.keys, &self.values) else {
            return SortedMapTable {
                keys: None,
                values: None,
                compare: self.compare.clone(),
            };
        };
        let keys = keys_rc.borrow();
        let values = values_rc.borrow();
        let total = keys.len();
        if total == 0 {
            return SortedMapTable {
                keys: None,
                values: None,
                compare: self.compare.clone(),
            };
        }
        let strictly_sorted = if total == 1 {
            true
        } else {
            let mut ok = true;
            match &self.compare {
                SortedCompare::Fn(f) => {
                    for i in 1..total {
                        if f(&keys[i - 1], &keys[i]) >= 0 {
                            ok = false;
                            break;
                        }
                    }
                }
                SortedCompare::Dyn(c) => {
                    let mut cmp = c.borrow_mut();
                    for i in 1..total {
                        if cmp(&keys[i - 1], &keys[i]) >= 0 {
                            ok = false;
                            break;
                        }
                    }
                }
            }
            ok
        };
        if strictly_sorted {
            return SortedMapTable {
                keys: Some(Rc::from(keys.as_slice())),
                values: Some(Rc::from(values.as_slice())),
                compare: self.compare.clone(),
            };
        }
        let mut order: Vec<usize> = (0..total).collect();
        let mut tmp: Vec<usize> = vec![0; total];
        let mut call_cmp = |a: &K, b: &K| -> i32 {
            match &self.compare {
                SortedCompare::Fn(f) => f(a, b),
                SortedCompare::Dyn(c) => (c.borrow_mut())(a, b),
            }
        };
        {
            let mut width = 1usize;
            while width < total {
                let step = width.saturating_mul(2);
                let mut start = 0usize;
                while start < total {
                    let mid = (start + width).min(total);
                    let end = (start + step).min(total);
                    let mut left = start;
                    let mut right = mid;
                    let mut k = start;
                    while left < mid && right < end {
                        if call_cmp(&keys[order[left]], &keys[order[right]]) > 0 {
                            tmp[k] = order[right];
                            right += 1;
                        } else {
                            tmp[k] = order[left];
                            left += 1;
                        }
                        k += 1;
                    }
                    while left < mid {
                        tmp[k] = order[left];
                        left += 1;
                        k += 1;
                    }
                    while right < end {
                        tmp[k] = order[right];
                        right += 1;
                        k += 1;
                    }
                    order[start..end].copy_from_slice(&tmp[start..end]);
                    start += step;
                }
                width = step;
            }
        }
        let mut out_keys: Vec<K> = Vec::with_capacity(total);
        let mut out_values: Vec<V> = Vec::with_capacity(total);
        {
            let mut i = 0usize;
            while i < total {
                let mut run = i;
                while run + 1 < total && call_cmp(&keys[order[run + 1]], &keys[order[i]]) == 0 {
                    run += 1;
                }
                let idx = order[run];
                out_keys.push(keys[idx].clone());
                out_values.push(values[idx].clone());
                i = run + 1;
            }
        }
        SortedMapTable {
            keys: Some(Rc::from(out_keys)),
            values: Some(Rc::from(out_values)),
            compare: self.compare.clone(),
        }
    }
}

impl<K: Clone, T: Clone> SortedMapTableBuilder<K, Vec<T>> {
    #[inline]
    pub fn entry_push(&mut self, key: &K, item: T) {
        if let (Some(keys_rc), Some(values_rc)) = (&self.keys, &self.values) {
            let mut keys = keys_rc.borrow_mut();
            let len = keys.len();
            if len > 0 {
                let mut found: Option<usize> = None;
                match &self.compare {
                    SortedCompare::Fn(f) => {
                        let mut index = len;
                        while index > 0 {
                            index -= 1;
                            if f(&keys[index], key) == 0 {
                                found = Some(index);
                                break;
                            }
                        }
                    }
                    SortedCompare::Dyn(c) => {
                        let mut cmp = c.borrow_mut();
                        let mut index = len;
                        while index > 0 {
                            index -= 1;
                            if cmp(&keys[index], key) == 0 {
                                found = Some(index);
                                break;
                            }
                        }
                    }
                }
                if let Some(index) = found {
                    values_rc.borrow_mut()[index].push(item);
                    return;
                }
            }
            keys.push((*key).clone());
            values_rc.borrow_mut().push(vec![item]);
            return;
        }
        self.keys
            .get_or_insert_with(|| Rc::new(RefCell::new(Vec::new())))
            .borrow_mut()
            .push((*key).clone());
        self.values
            .get_or_insert_with(|| Rc::new(RefCell::new(Vec::new())))
            .borrow_mut()
            .push(vec![item]);
    }
}

pub struct SortedSetTable<K> {
    pub keys: Option<Rc<[K]>>,
    pub compare: SortedCompare<K>,
}

impl<K> SortedSetTable<K> {
    #[inline]
    pub fn keys_slice(&self) -> &[K] {
        match &self.keys {
            Some(k) => k,
            None => &[],
        }
    }
}

impl<K> Clone for SortedSetTable<K> {
    #[inline]
    fn clone(&self) -> Self {
        Self {
            keys: match &self.keys { Some(k) => Some(Rc::clone(k)), None => None },
            compare: self.compare.clone(),
        }
    }
}

impl<K: PartialEq> PartialEq for SortedSetTable<K> {
    fn eq(&self, other: &Self) -> bool {
        self.keys_slice() == other.keys_slice()
    }
}
impl<K: Eq> Eq for SortedSetTable<K> {}
impl<K: std::fmt::Debug> std::fmt::Debug for SortedSetTable<K> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        f.debug_list().entries(self.keys_slice().iter()).finish()
    }
}
impl<K: std::fmt::Display> std::fmt::Display for SortedSetTable<K> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        let keys = self.keys_slice();
        f.write_str("[")?;
        for i in 0..keys.len() {
            if i > 0 { f.write_str(", ")?; }
            write!(f, "{}", keys[i])?;
        }
        f.write_str("]")
    }
}
impl<K: core::hash::Hash> core::hash::Hash for SortedSetTable<K> {
    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {
        self.keys_slice().hash(state);
    }
}

impl<K: Clone + Ord + \'static> SortedSetTable<K> {
    pub fn builder() -> SortedSetTableBuilder<K> {
        SortedSetTableBuilder {
            keys: None,
            compare: SortedCompare::Fn(sorted_table_ord_compare::<K>),
        }
    }
}

impl<K: Clone + Ord + \'static> Default for SortedSetTable<K> {
    fn default() -> Self {
        Self {
            keys: None,
            compare: SortedCompare::Fn(sorted_table_ord_compare::<K>),
        }
    }
}

impl<K: Clone> SortedSetTable<K> {
    pub fn new(keys: Vec<K>, compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> Self {
        let keys = if keys.is_empty() { None } else { Some(Rc::from(keys)) };
        Self {
            keys,
            compare: SortedCompare::Dyn(compare),
        }
    }

    #[inline]
    pub fn has(&self, key: &K) -> bool {
        self.locate(key) >= 0
    }

    #[inline]
    pub fn size(&self) -> i32 {
        i32::from_ne_bytes(u32::try_from(self.keys_slice().len() & 4294967295).unwrap_or(0).to_ne_bytes())
    }

    #[inline]
    pub fn at(&self, index: i32) -> K {
        self.keys_slice()[usize::try_from(index).unwrap_or(0)].clone()
    }

    #[inline]
    fn locate(&self, key: &K) -> i32 {
        let keys = self.keys_slice();
        let mut low = 0usize;
        let mut high = keys.len();
        match &self.compare {
            SortedCompare::Fn(f) => {
                while low < high {
                    let mid = low + ((high - low) >> 1);
                    let order = f(&keys[mid], key);
                    if order < 0 {
                        low = mid + 1;
                    } else if order > 0 {
                        high = mid;
                    } else {
                        return i32::try_from(mid).unwrap_or(-1);
                    }
                }
            }
            SortedCompare::Dyn(c) => {
                let mut cmp = c.borrow_mut();
                while low < high {
                    let mid = low + ((high - low) >> 1);
                    let order = cmp(&keys[mid], key);
                    if order < 0 {
                        low = mid + 1;
                    } else if order > 0 {
                        high = mid;
                    } else {
                        return i32::try_from(mid).unwrap_or(-1);
                    }
                }
            }
        }
        -1
    }
}

impl SortedSetTable<String> {
    #[inline]
    pub fn has_str(&self, key: &str) -> bool {
        self.keys_slice().binary_search_by(|k| sorted_table_utf16_cmp(k, key)).is_ok()
    }
}

impl<K: Clone + std::fmt::Display> SortedSetTable<K> {
    pub fn to_string(&self) -> String {
        let keys = self.keys_slice();
        let mut out = String::from("[");
        let mut i = 0usize;
        while i < keys.len() {
            if i > 0 {
                out.push_str(", ");
            }
            out.push_str(&format!("{}", &keys[i]));
            i += 1;
        }
        out.push_str("]");
        out
    }
}

impl<K: Clone + PartialEq> SortedSetTable<K> {
    pub fn content_equals(&self, other: SortedSetTable<K>) -> bool {
        self.keys_slice() == other.keys_slice()
    }
}

pub struct SortedSetTableBuilder<K> {
    pub keys: Option<Rc<RefCell<Vec<K>>>>,
    pub compare: SortedCompare<K>,
}

impl<K: std::fmt::Debug> std::fmt::Debug for SortedSetTableBuilder<K> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        f.debug_struct("SortedSetTableBuilder")
            .field("keys", &self.keys)
            .finish()
    }
}

impl<K: Clone> Clone for SortedSetTableBuilder<K> {
    fn clone(&self) -> Self {
        Self {
            keys: match &self.keys {
                Some(k) => Some(Rc::clone(k)),
                None => None,
            },
            compare: self.compare.clone(),
        }
    }
}

impl<K: Clone> SortedSetTableBuilder<K> {
    pub fn new(keys: Vec<K>, compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> Self {
        if keys.is_empty() {
            Self {
                keys: None,
                compare: SortedCompare::Dyn(compare),
            }
        } else {
            Self {
                keys: Some(Rc::new(RefCell::new(keys))),
                compare: SortedCompare::Dyn(compare),
            }
        }
    }

    pub fn put(&mut self, key: &K) {
        self.keys
            .get_or_insert_with(|| Rc::new(RefCell::new(Vec::new())))
            .borrow_mut()
            .push((*key).clone());
    }

    #[inline]
    pub fn reserve(&mut self, additional: usize) {
        if additional == 0 {
            return;
        }
        self.keys
            .get_or_insert_with(|| Rc::new(RefCell::new(Vec::new())))
            .borrow_mut()
            .reserve(additional);
    }

    pub fn build(&self) -> SortedSetTable<K> {
        let Some(keys_rc) = &self.keys else {
            return SortedSetTable {
                keys: None,
                compare: self.compare.clone(),
            };
        };
        let keys = keys_rc.borrow();
        let total = keys.len();
        if total == 0 {
            return SortedSetTable {
                keys: None,
                compare: self.compare.clone(),
            };
        }
        let strictly_sorted = if total == 1 {
            true
        } else {
            let mut ok = true;
            match &self.compare {
                SortedCompare::Fn(f) => {
                    for i in 1..total {
                        if f(&keys[i - 1], &keys[i]) >= 0 {
                            ok = false;
                            break;
                        }
                    }
                }
                SortedCompare::Dyn(c) => {
                    let mut cmp = c.borrow_mut();
                    for i in 1..total {
                        if cmp(&keys[i - 1], &keys[i]) >= 0 {
                            ok = false;
                            break;
                        }
                    }
                }
            }
            ok
        };
        if strictly_sorted {
            return SortedSetTable {
                keys: Some(Rc::from(keys.as_slice())),
                compare: self.compare.clone(),
            };
        }
        let mut order: Vec<usize> = (0..total).collect();
        let mut tmp: Vec<usize> = vec![0; total];
        let mut call_cmp = |a: &K, b: &K| -> i32 {
            match &self.compare {
                SortedCompare::Fn(f) => f(a, b),
                SortedCompare::Dyn(c) => (c.borrow_mut())(a, b),
            }
        };
        {
            let mut width = 1usize;
            while width < total {
                let step = width.saturating_mul(2);
                let mut start = 0usize;
                while start < total {
                    let mid = (start + width).min(total);
                    let end = (start + step).min(total);
                    let mut left = start;
                    let mut right = mid;
                    let mut k = start;
                    while left < mid && right < end {
                        if call_cmp(&keys[order[left]], &keys[order[right]]) > 0 {
                            tmp[k] = order[right];
                            right += 1;
                        } else {
                            tmp[k] = order[left];
                            left += 1;
                        }
                        k += 1;
                    }
                    while left < mid {
                        tmp[k] = order[left];
                        left += 1;
                        k += 1;
                    }
                    while right < end {
                        tmp[k] = order[right];
                        right += 1;
                        k += 1;
                    }
                    order[start..end].copy_from_slice(&tmp[start..end]);
                    start += step;
                }
                width = step;
            }
        }
        let mut out_keys: Vec<K> = Vec::with_capacity(total);
        {
            let mut i = 0usize;
            while i < total {
                let mut run = i;
                while run + 1 < total && call_cmp(&keys[order[run + 1]], &keys[order[i]]) == 0 {
                    run += 1;
                }
                out_keys.push(keys[order[run]].clone());
                i = run + 1;
            }
        }
        SortedSetTable {
            keys: Some(Rc::from(out_keys)),
            compare: self.compare.clone(),
        }
    }
}

#[cfg(test)]
mod sorted_table_sharing_tests {
    use super::*;

    fn str_cmp() -> Rc<RefCell<dyn FnMut(&UString, &UString) -> i32>> {
        Rc::new(RefCell::new(|a: &UString, b: &UString| {
            SortedTable::sorted_table_compare_strings(a.as_ustr(), b.as_ustr())
        }))
    }

    fn int_cmp() -> Rc<RefCell<dyn FnMut(&i32, &i32) -> i32>> {
        Rc::new(RefCell::new(|a: &i32, b: &i32| {
            SortedTable::sorted_table_compare_ints(*a, *b)
        }))
    }

    #[test]
    fn sorted_table_compare_parity() {
        assert_eq!(SortedTable::sorted_table_compare_ints(-5, 3), -1);
        assert_eq!(SortedTable::sorted_table_compare_ints(3, -5), 1);
        assert_eq!(SortedTable::sorted_table_compare_ints(7, 7), 0);

        assert_eq!(SortedTable::sorted_table_compare_strings(UString::from("a").as_ustr(), UString::from("ab").as_ustr()), -1);
        assert_eq!(SortedTable::sorted_table_compare_strings(UString::from("ab").as_ustr(), UString::from("a").as_ustr()), 1);
        assert_eq!(SortedTable::sorted_table_compare_strings(UString::from("ab").as_ustr(), UString::from("ab").as_ustr()), 0);

        // UTF-16 code-unit order: astral lead surrogate (0xD83D) sorts before BMP >= 0xE000 (0xFF21).
        let astral = UString::from("\u{1F600}");
        let fullwidth = UString::from("\u{FF21}");
        assert_eq!(SortedTable::sorted_table_compare_strings(astral.as_ustr(), fullwidth.as_ustr()), -1);
        assert_eq!(SortedTable::sorted_table_compare_strings(fullwidth.as_ustr(), astral.as_ustr()), 1);
    }

    #[test]
    fn sorted_map_table_clone_is_o1_shared_and_dedups_last_put() {
        let mut b = SortedTable::sorted_table_map_builder::<UString, i32>(str_cmp());
        b.put(&UString::from("b"), &1);
        b.put(&UString::from("a"), &2);
        b.put(&UString::from("b"), &3);
        assert_eq!(b.get(&UString::from("b")), Some(3));
        assert_eq!(b.get(&UString::from("missing")), None);

        // Built tables are immutable snapshots unaffected by subsequent builder mutations.
        let t1 = b.build();
        let t2 = t1.clone();

        // Cloned builder shares mutable storage with the original builder (reference semantics).
        let mut b_branch = b.clone();
        b_branch.put(&UString::from("c"), &9);
        b_branch.put(&UString::from("a"), &99);
        assert_eq!(b.get(&UString::from("c")), Some(9));
        assert_eq!(b.get(&UString::from("a")), Some(99));

        let t_branch = b_branch.build();

        assert!(match (&t1.keys, &t2.keys) {
            (Some(a), Some(b)) => Rc::ptr_eq(a, b),
            _ => false,
        });
        assert!(match (&t1.values, &t2.values) {
            (Some(a), Some(b)) => Rc::ptr_eq(a, b),
            _ => false,
        });
        assert!(match (&t1.compare, &t2.compare) {
            (SortedCompare::Dyn(a), SortedCompare::Dyn(b)) => Rc::ptr_eq(a, b),
            (SortedCompare::Fn(a), SortedCompare::Fn(b)) => std::ptr::fn_addr_eq(*a, *b),
            _ => false,
        });
        assert_eq!(t1.size(), 2);
        assert_eq!(t1.key_at(0), UString::from("a"));
        assert_eq!(t1.value_at(0), 2);
        assert_eq!(t1.key_at(1), UString::from("b"));
        assert_eq!(t1.value_at(1), 3);
        assert!(t1.has(&UString::from("a")));
        assert!(!t1.has(&UString::from("c")));
        assert_eq!(t1.get(&UString::from("a")), Some(2));
        assert_eq!(t1.get(&UString::from("b")), Some(3));
        assert_eq!(t1.get(&UString::from("c")), None);
        assert!(t1.content_equals(t2));
        assert!(!t1.content_equals(t_branch.clone()));
        assert_eq!(t_branch.size(), 3);
        assert_eq!(t_branch.get(&UString::from("a")), Some(99));
        assert_eq!(t_branch.get(&UString::from("c")), Some(9));

        let empty = SortedTable::sorted_table_map_builder::<UString, i32>(str_cmp()).build();
        assert_eq!(empty.size(), 0);
        assert!(!empty.has(&UString::from("a")));
        assert_eq!(empty.get(&UString::from("a")), None);
        assert_eq!(empty.to_string(), "{}");
    }

    #[test]
    fn sorted_map_table_content_equals_checks_keys_and_values() {
        let mut b1 = SortedTable::sorted_table_map_builder::<i32, i32>(int_cmp());
        b1.put(&2, &20);
        b1.put(&1, &10);
        let t1 = b1.build();

        let mut b2 = SortedTable::sorted_table_map_builder::<i32, i32>(int_cmp());
        b2.put(&1, &10);
        b2.put(&2, &20);
        let t2 = b2.build();
        assert!(t1.content_equals(t2));

        let mut b3 = SortedTable::sorted_table_map_builder::<i32, i32>(int_cmp());
        b3.put(&1, &10);
        b3.put(&2, &21);
        assert!(!t1.content_equals(b3.build()));

        let mut b4 = SortedTable::sorted_table_map_builder::<i32, i32>(int_cmp());
        b4.put(&1, &10);
        b4.put(&3, &20);
        assert!(!t1.content_equals(b4.build()));
    }

    #[test]
    fn sorted_set_table_clone_is_o1_shared_and_dedups() {
        let mut b = SortedTable::sorted_table_set_builder::<i32>(int_cmp());
        b.put(&3);
        b.put(&-1);
        b.put(&3);
        b.put(&2);

        let s1 = b.build();
        let s2 = s1.clone();

        let mut b_branch = b.clone();
        b_branch.put(&10);
        let s_branch = b_branch.build();
        assert!(b.build().has(&10));

        assert!(match (&s1.keys, &s2.keys) {
            (Some(a), Some(b)) => Rc::ptr_eq(a, b),
            _ => false,
        });
        assert!(match (&s1.compare, &s2.compare) {
            (SortedCompare::Dyn(a), SortedCompare::Dyn(b)) => Rc::ptr_eq(a, b),
            (SortedCompare::Fn(a), SortedCompare::Fn(b)) => std::ptr::fn_addr_eq(*a, *b),
            _ => false,
        });
        assert_eq!(s1.size(), 3);
        assert_eq!(s1.at(0), -1);
        assert_eq!(s1.at(1), 2);
        assert_eq!(s1.at(2), 3);
        assert!(s1.has(&2));
        assert!(!s1.has(&4));
        assert!(!s1.has(&10));
        assert!(s1.content_equals(s2));
        assert!(!s1.content_equals(s_branch.clone()));
        assert_eq!(s_branch.size(), 4);
        assert!(s_branch.has(&10));

        let empty = SortedTable::sorted_table_set_builder::<i32>(int_cmp()).build();
        assert_eq!(empty.size(), 0);
        assert!(!empty.has(&0));
        assert_eq!(empty.to_string(), "[]");
    }
}
';

    /**
        Business ABI adapter appended to the compiled runtime.Graphemes
        class in graphemes.rs
        (docs/specs/stdlib/11-grapheme-clusters.md). The boundary vector
        of boundaries crosses whole from the resident i32 domain into the
        business u32 domain; Array results have no call-site cast
        machinery, so the adapter casts each element once here, the
        pattern of USTRING_ABI_SOURCE above.
    **/
    public static final GRAPHEMES_TABLE_SOURCE = '
pub static TABLE: std::sync::LazyLock<std::sync::Arc<[i32]>> = std::sync::LazyLock::new(|| std::sync::Arc::from([
    0, 9, 3, 0xa, 0xa, 2, 0xb, 0xc,
    3, 0xd, 0xd, 1, 0xe, 0x1f, 3, 0x7f,
    0x9f, 3, 0xa9, 0xa9, 0x10, 0xad, 0xad, 3,
    0xae, 0xae, 0x10, 0x300, 0x36f, 0x64, 0x483, 0x487,
    0x64, 0x488, 0x489, 0x64, 0x591, 0x5bd, 0x64, 0x5bf,
    0x5bf, 0x64, 0x5c1, 0x5c2, 0x64, 0x5c4, 0x5c5, 0x64,
    0x5c7, 0x5c7, 0x64, 0x600, 0x605, 7, 0x610, 0x61a,
    0x64, 0x61c, 0x61c, 3, 0x64b, 0x65f, 0x64, 0x670,
    0x670, 0x64, 0x6d6, 0x6dc, 0x64, 0x6dd, 0x6dd, 7,
    0x6df, 0x6e4, 0x64, 0x6e7, 0x6e8, 0x64, 0x6ea, 0x6ed,
    0x64, 0x70f, 0x70f, 7, 0x711, 0x711, 0x64, 0x730,
    0x74a, 0x64, 0x7a6, 0x7b0, 0x64, 0x7eb, 0x7f3, 0x64,
    0x7fd, 0x7fd, 0x64, 0x816, 0x819, 0x64, 0x81b, 0x823,
    0x64, 0x825, 0x827, 0x64, 0x829, 0x82d, 0x64, 0x859,
    0x85b, 0x64, 0x890, 0x891, 7, 0x897, 0x89f, 0x64,
    0x8ca, 0x8e1, 0x64, 0x8e2, 0x8e2, 7, 0x8e3, 0x902,
    0x64, 0x903, 0x903, 8, 0x915, 0x939, 0x20, 0x93a,
    0x93a, 0x64, 0x93b, 0x93b, 8, 0x93c, 0x93c, 0x64,
    0x93e, 0x940, 8, 0x941, 0x948, 0x64, 0x949, 0x94c,
    8, 0x94d, 0x94d, 0x44, 0x94e, 0x94f, 8, 0x951,
    0x957, 0x64, 0x958, 0x95f, 0x20, 0x962, 0x963, 0x64,
    0x978, 0x97f, 0x20, 0x981, 0x981, 0x64, 0x982, 0x983,
    8, 0x995, 0x9a8, 0x20, 0x9aa, 0x9b0, 0x20, 0x9b2,
    0x9b2, 0x20, 0x9b6, 0x9b9, 0x20, 0x9bc, 0x9bc, 0x64,
    0x9be, 0x9be, 0x64, 0x9bf, 0x9c0, 8, 0x9c1, 0x9c4,
    0x64, 0x9c7, 0x9c8, 8, 0x9cb, 0x9cc, 8, 0x9cd,
    0x9cd, 0x44, 0x9d7, 0x9d7, 0x64, 0x9dc, 0x9dd, 0x20,
    0x9df, 0x9df, 0x20, 0x9e2, 0x9e3, 0x64, 0x9f0, 0x9f1,
    0x20, 0x9fe, 0x9fe, 0x64, 0xa01, 0xa02, 0x64, 0xa03,
    0xa03, 8, 0xa3c, 0xa3c, 0x64, 0xa3e, 0xa40, 8,
    0xa41, 0xa42, 0x64, 0xa47, 0xa48, 0x64, 0xa4b, 0xa4d,
    0x64, 0xa51, 0xa51, 0x64, 0xa70, 0xa71, 0x64, 0xa75,
    0xa75, 0x64, 0xa81, 0xa82, 0x64, 0xa83, 0xa83, 8,
    0xa95, 0xaa8, 0x20, 0xaaa, 0xab0, 0x20, 0xab2, 0xab3,
    0x20, 0xab5, 0xab9, 0x20, 0xabc, 0xabc, 0x64, 0xabe,
    0xac0, 8, 0xac1, 0xac5, 0x64, 0xac7, 0xac8, 0x64,
    0xac9, 0xac9, 8, 0xacb, 0xacc, 8, 0xacd, 0xacd,
    0x44, 0xae2, 0xae3, 0x64, 0xaf9, 0xaf9, 0x20, 0xafa,
    0xaff, 0x64, 0xb01, 0xb01, 0x64, 0xb02, 0xb03, 8,
    0xb15, 0xb28, 0x20, 0xb2a, 0xb30, 0x20, 0xb32, 0xb33,
    0x20, 0xb35, 0xb39, 0x20, 0xb3c, 0xb3c, 0x64, 0xb3e,
    0xb3e, 0x64, 0xb3f, 0xb3f, 0x64, 0xb40, 0xb40, 8,
    0xb41, 0xb44, 0x64, 0xb47, 0xb48, 8, 0xb4b, 0xb4c,
    8, 0xb4d, 0xb4d, 0x44, 0xb55, 0xb56, 0x64, 0xb57,
    0xb57, 0x64, 0xb5c, 0xb5d, 0x20, 0xb5f, 0xb5f, 0x20,
    0xb62, 0xb63, 0x64, 0xb71, 0xb71, 0x20, 0xb82, 0xb82,
    0x64, 0xbbe, 0xbbe, 0x64, 0xbbf, 0xbbf, 8, 0xbc0,
    0xbc0, 0x64, 0xbc1, 0xbc2, 8, 0xbc6, 0xbc8, 8,
    0xbca, 0xbcc, 8, 0xbcd, 0xbcd, 0x64, 0xbd7, 0xbd7,
    0x64, 0xc00, 0xc00, 0x64, 0xc01, 0xc03, 8, 0xc04,
    0xc04, 0x64, 0xc15, 0xc28, 0x20, 0xc2a, 0xc39, 0x20,
    0xc3c, 0xc3c, 0x64, 0xc3e, 0xc40, 0x64, 0xc41, 0xc44,
    8, 0xc46, 0xc48, 0x64, 0xc4a, 0xc4c, 0x64, 0xc4d,
    0xc4d, 0x44, 0xc55, 0xc56, 0x64, 0xc58, 0xc5a, 0x20,
    0xc62, 0xc63, 0x64, 0xc81, 0xc81, 0x64, 0xc82, 0xc83,
    8, 0xcbc, 0xcbc, 0x64, 0xcbe, 0xcbe, 8, 0xcbf,
    0xcbf, 0x64, 0xcc0, 0xcc0, 0x64, 0xcc1, 0xcc1, 8,
    0xcc2, 0xcc2, 0x64, 0xcc3, 0xcc4, 8, 0xcc6, 0xcc6,
    0x64, 0xcc7, 0xcc8, 0x64, 0xcca, 0xccb, 0x64, 0xccc,
    0xccd, 0x64, 0xcd5, 0xcd6, 0x64, 0xce2, 0xce3, 0x64,
    0xcf3, 0xcf3, 8, 0xd00, 0xd01, 0x64, 0xd02, 0xd03,
    8, 0xd15, 0xd3a, 0x20, 0xd3b, 0xd3c, 0x64, 0xd3e,
    0xd3e, 0x64, 0xd3f, 0xd40, 8, 0xd41, 0xd44, 0x64,
    0xd46, 0xd48, 8, 0xd4a, 0xd4c, 8, 0xd4d, 0xd4d,
    0x44, 0xd4e, 0xd4e, 7, 0xd57, 0xd57, 0x64, 0xd62,
    0xd63, 0x64, 0xd81, 0xd81, 0x64, 0xd82, 0xd83, 8,
    0xdca, 0xdca, 0x64, 0xdcf, 0xdcf, 0x64, 0xdd0, 0xdd1,
    8, 0xdd2, 0xdd4, 0x64, 0xdd6, 0xdd6, 0x64, 0xdd8,
    0xdde, 8, 0xddf, 0xddf, 0x64, 0xdf2, 0xdf3, 8,
    0xe31, 0xe31, 0x64, 0xe33, 0xe33, 8, 0xe34, 0xe3a,
    0x64, 0xe47, 0xe4e, 0x64, 0xeb1, 0xeb1, 0x64, 0xeb3,
    0xeb3, 8, 0xeb4, 0xebc, 0x64, 0xec8, 0xece, 0x64,
    0xf18, 0xf19, 0x64, 0xf35, 0xf35, 0x64, 0xf37, 0xf37,
    0x64, 0xf39, 0xf39, 0x64, 0xf3e, 0xf3f, 8, 0xf71,
    0xf7e, 0x64, 0xf7f, 0xf7f, 8, 0xf80, 0xf84, 0x64,
    0xf86, 0xf87, 0x64, 0xf8d, 0xf97, 0x64, 0xf99, 0xfbc,
    0x64, 0xfc6, 0xfc6, 0x64, 0x1000, 0x102a, 0x20, 0x102d,
    0x1030, 0x64, 0x1031, 0x1031, 8, 0x1032, 0x1037, 0x64,
    0x1039, 0x1039, 0x44, 0x103a, 0x103a, 0x64, 0x103b, 0x103c,
    8, 0x103d, 0x103e, 0x64, 0x103f, 0x103f, 0x20, 0x1050,
    0x1055, 0x20, 0x1056, 0x1057, 8, 0x1058, 0x1059, 0x64,
    0x105a, 0x105d, 0x20, 0x105e, 0x1060, 0x64, 0x1061, 0x1061,
    0x20, 0x1065, 0x1066, 0x20, 0x106e, 0x1070, 0x20, 0x1071,
    0x1074, 0x64, 0x1075, 0x1081, 0x20, 0x1082, 0x1082, 0x64,
    0x1084, 0x1084, 8, 0x1085, 0x1086, 0x64, 0x108d, 0x108d,
    0x64, 0x108e, 0x108e, 0x20, 0x109d, 0x109d, 0x64, 0x1100,
    0x115f, 9, 0x1160, 0x11a7, 0xa, 0x11a8, 0x11ff, 0xb,
    0x135d, 0x135f, 0x64, 0x1712, 0x1714, 0x64, 0x1715, 0x1715,
    0x64, 0x1732, 0x1733, 0x64, 0x1734, 0x1734, 0x64, 0x1752,
    0x1753, 0x64, 0x1772, 0x1773, 0x64, 0x1780, 0x17b3, 0x20,
    0x17b4, 0x17b5, 0x64, 0x17b6, 0x17b6, 8, 0x17b7, 0x17bd,
    0x64, 0x17be, 0x17c5, 8, 0x17c6, 0x17c6, 0x64, 0x17c7,
    0x17c8, 8, 0x17c9, 0x17d1, 0x64, 0x17d2, 0x17d2, 0x44,
    0x17d3, 0x17d3, 0x64, 0x17dd, 0x17dd, 0x64, 0x180b, 0x180d,
    0x64, 0x180e, 0x180e, 3, 0x180f, 0x180f, 0x64, 0x1885,
    0x1886, 0x64, 0x18a9, 0x18a9, 0x64, 0x1920, 0x1922, 0x64,
    0x1923, 0x1926, 8, 0x1927, 0x1928, 0x64, 0x1929, 0x192b,
    8, 0x1930, 0x1931, 8, 0x1932, 0x1932, 0x64, 0x1933,
    0x1938, 8, 0x1939, 0x193b, 0x64, 0x1a17, 0x1a18, 0x64,
    0x1a19, 0x1a1a, 8, 0x1a1b, 0x1a1b, 0x64, 0x1a20, 0x1a54,
    0x20, 0x1a55, 0x1a55, 8, 0x1a56, 0x1a56, 0x64, 0x1a57,
    0x1a57, 8, 0x1a58, 0x1a5e, 0x64, 0x1a60, 0x1a60, 0x44,
    0x1a62, 0x1a62, 0x64, 0x1a65, 0x1a6c, 0x64, 0x1a6d, 0x1a72,
    8, 0x1a73, 0x1a7c, 0x64, 0x1a7f, 0x1a7f, 0x64, 0x1ab0,
    0x1abd, 0x64, 0x1abe, 0x1abe, 0x64, 0x1abf, 0x1add, 0x64,
    0x1ae0, 0x1aeb, 0x64, 0x1b00, 0x1b03, 0x64, 0x1b04, 0x1b04,
    8, 0x1b0b, 0x1b0c, 0x20, 0x1b13, 0x1b33, 0x20, 0x1b34,
    0x1b34, 0x64, 0x1b35, 0x1b35, 0x64, 0x1b36, 0x1b3a, 0x64,
    0x1b3b, 0x1b3b, 0x64, 0x1b3c, 0x1b3c, 0x64, 0x1b3d, 0x1b3d,
    0x64, 0x1b3e, 0x1b41, 8, 0x1b42, 0x1b42, 0x64, 0x1b43,
    0x1b43, 0x64, 0x1b44, 0x1b44, 0x44, 0x1b45, 0x1b4c, 0x20,
    0x1b6b, 0x1b73, 0x64, 0x1b80, 0x1b81, 0x64, 0x1b82, 0x1b82,
    8, 0x1b83, 0x1ba0, 0x20, 0x1ba1, 0x1ba1, 8, 0x1ba2,
    0x1ba5, 0x64, 0x1ba6, 0x1ba7, 8, 0x1ba8, 0x1ba9, 0x64,
    0x1baa, 0x1baa, 0x64, 0x1bab, 0x1bab, 0x44, 0x1bac, 0x1bad,
    0x64, 0x1bae, 0x1baf, 0x20, 0x1bbb, 0x1bbd, 0x20, 0x1be6,
    0x1be6, 0x64, 0x1be7, 0x1be7, 8, 0x1be8, 0x1be9, 0x64,
    0x1bea, 0x1bec, 8, 0x1bed, 0x1bed, 0x64, 0x1bee, 0x1bee,
    8, 0x1bef, 0x1bf1, 0x64, 0x1bf2, 0x1bf3, 0x64, 0x1c24,
    0x1c2b, 8, 0x1c2c, 0x1c33, 0x64, 0x1c34, 0x1c35, 8,
    0x1c36, 0x1c37, 0x64, 0x1cd0, 0x1cd2, 0x64, 0x1cd4, 0x1ce0,
    0x64, 0x1ce1, 0x1ce1, 8, 0x1ce2, 0x1ce8, 0x64, 0x1ced,
    0x1ced, 0x64, 0x1cf4, 0x1cf4, 0x64, 0x1cf7, 0x1cf7, 8,
    0x1cf8, 0x1cf9, 0x64, 0x1dc0, 0x1dff, 0x64, 0x200b, 0x200b,
    3, 0x200c, 0x200c, 4, 0x200d, 0x200d, 0x65, 0x200e,
    0x200f, 3, 0x2028, 0x2028, 3, 0x2029, 0x2029, 3,
    0x202a, 0x202e, 3, 0x203c, 0x203c, 0x10, 0x2049, 0x2049,
    0x10, 0x2060, 0x2064, 3, 0x2065, 0x2065, 3, 0x2066,
    0x206f, 3, 0x20d0, 0x20dc, 0x64, 0x20dd, 0x20e0, 0x64,
    0x20e1, 0x20e1, 0x64, 0x20e2, 0x20e4, 0x64, 0x20e5, 0x20f0,
    0x64, 0x2122, 0x2122, 0x10, 0x2139, 0x2139, 0x10, 0x2194,
    0x2199, 0x10, 0x21a9, 0x21aa, 0x10, 0x231a, 0x231b, 0x10,
    0x2328, 0x2328, 0x10, 0x23cf, 0x23cf, 0x10, 0x23e9, 0x23ec,
    0x10, 0x23ed, 0x23ee, 0x10, 0x23ef, 0x23ef, 0x10, 0x23f0,
    0x23f0, 0x10, 0x23f1, 0x23f2, 0x10, 0x23f3, 0x23f3, 0x10,
    0x23f8, 0x23fa, 0x10, 0x24c2, 0x24c2, 0x10, 0x25aa, 0x25ab,
    0x10, 0x25b6, 0x25b6, 0x10, 0x25c0, 0x25c0, 0x10, 0x25fb,
    0x25fe, 0x10, 0x2600, 0x2601, 0x10, 0x2602, 0x2603, 0x10,
    0x2604, 0x2604, 0x10, 0x260e, 0x260e, 0x10, 0x2611, 0x2611,
    0x10, 0x2614, 0x2615, 0x10, 0x2618, 0x2618, 0x10, 0x261d,
    0x261d, 0x10, 0x2620, 0x2620, 0x10, 0x2622, 0x2623, 0x10,
    0x2626, 0x2626, 0x10, 0x262a, 0x262a, 0x10, 0x262e, 0x262e,
    0x10, 0x262f, 0x262f, 0x10, 0x2638, 0x2639, 0x10, 0x263a,
    0x263a, 0x10, 0x2640, 0x2640, 0x10, 0x2642, 0x2642, 0x10,
    0x2648, 0x2653, 0x10, 0x265f, 0x265f, 0x10, 0x2660, 0x2660,
    0x10, 0x2663, 0x2663, 0x10, 0x2665, 0x2666, 0x10, 0x2668,
    0x2668, 0x10, 0x267b, 0x267b, 0x10, 0x267e, 0x267e, 0x10,
    0x267f, 0x267f, 0x10, 0x2692, 0x2692, 0x10, 0x2693, 0x2693,
    0x10, 0x2694, 0x2694, 0x10, 0x2695, 0x2695, 0x10, 0x2696,
    0x2697, 0x10, 0x2699, 0x2699, 0x10, 0x269b, 0x269c, 0x10,
    0x26a0, 0x26a1, 0x10, 0x26a7, 0x26a7, 0x10, 0x26aa, 0x26ab,
    0x10, 0x26b0, 0x26b1, 0x10, 0x26bd, 0x26be, 0x10, 0x26c4,
    0x26c5, 0x10, 0x26c8, 0x26c8, 0x10, 0x26ce, 0x26ce, 0x10,
    0x26cf, 0x26cf, 0x10, 0x26d1, 0x26d1, 0x10, 0x26d3, 0x26d3,
    0x10, 0x26d4, 0x26d4, 0x10, 0x26e9, 0x26e9, 0x10, 0x26ea,
    0x26ea, 0x10, 0x26f0, 0x26f1, 0x10, 0x26f2, 0x26f3, 0x10,
    0x26f4, 0x26f4, 0x10, 0x26f5, 0x26f5, 0x10, 0x26f7, 0x26f9,
    0x10, 0x26fa, 0x26fa, 0x10, 0x26fd, 0x26fd, 0x10, 0x2702,
    0x2702, 0x10, 0x2705, 0x2705, 0x10, 0x2708, 0x270c, 0x10,
    0x270d, 0x270d, 0x10, 0x270f, 0x270f, 0x10, 0x2712, 0x2712,
    0x10, 0x2714, 0x2714, 0x10, 0x2716, 0x2716, 0x10, 0x271d,
    0x271d, 0x10, 0x2721, 0x2721, 0x10, 0x2728, 0x2728, 0x10,
    0x2733, 0x2734, 0x10, 0x2744, 0x2744, 0x10, 0x2747, 0x2747,
    0x10, 0x274c, 0x274c, 0x10, 0x274e, 0x274e, 0x10, 0x2753,
    0x2755, 0x10, 0x2757, 0x2757, 0x10, 0x2763, 0x2763, 0x10,
    0x2764, 0x2764, 0x10, 0x2795, 0x2797, 0x10, 0x27a1, 0x27a1,
    0x10, 0x27b0, 0x27b0, 0x10, 0x27bf, 0x27bf, 0x10, 0x2934,
    0x2935, 0x10, 0x2b05, 0x2b07, 0x10, 0x2b1b, 0x2b1c, 0x10,
    0x2b50, 0x2b50, 0x10, 0x2b55, 0x2b55, 0x10, 0x2cef, 0x2cf1,
    0x64, 0x2d7f, 0x2d7f, 0x64, 0x2de0, 0x2dff, 0x64, 0x302a,
    0x302d, 0x64, 0x302e, 0x302f, 0x64, 0x3030, 0x3030, 0x10,
    0x303d, 0x303d, 0x10, 0x3099, 0x309a, 0x64, 0x3297, 0x3297,
    0x10, 0x3299, 0x3299, 0x10, 0xa66f, 0xa66f, 0x64, 0xa670,
    0xa672, 0x64, 0xa674, 0xa67d, 0x64, 0xa69e, 0xa69f, 0x64,
    0xa6f0, 0xa6f1, 0x64, 0xa802, 0xa802, 0x64, 0xa806, 0xa806,
    0x64, 0xa80b, 0xa80b, 0x64, 0xa823, 0xa824, 8, 0xa825,
    0xa826, 0x64, 0xa827, 0xa827, 8, 0xa82c, 0xa82c, 0x64,
    0xa880, 0xa881, 8, 0xa8b4, 0xa8c3, 8, 0xa8c4, 0xa8c5,
    0x64, 0xa8e0, 0xa8f1, 0x64, 0xa8ff, 0xa8ff, 0x64, 0xa926,
    0xa92d, 0x64, 0xa947, 0xa951, 0x64, 0xa952, 0xa952, 8,
    0xa953, 0xa953, 0x64, 0xa960, 0xa97c, 9, 0xa980, 0xa982,
    0x64, 0xa983, 0xa983, 8, 0xa989, 0xa98b, 0x20, 0xa98f,
    0xa9b2, 0x20, 0xa9b3, 0xa9b3, 0x64, 0xa9b4, 0xa9b5, 8,
    0xa9b6, 0xa9b9, 0x64, 0xa9ba, 0xa9bb, 8, 0xa9bc, 0xa9bd,
    0x64, 0xa9be, 0xa9bf, 8, 0xa9c0, 0xa9c0, 0x44, 0xa9e0,
    0xa9e4, 0x20, 0xa9e5, 0xa9e5, 0x64, 0xa9e7, 0xa9ef, 0x20,
    0xa9fa, 0xa9fe, 0x20, 0xaa29, 0xaa2e, 0x64, 0xaa2f, 0xaa30,
    8, 0xaa31, 0xaa32, 0x64, 0xaa33, 0xaa34, 8, 0xaa35,
    0xaa36, 0x64, 0xaa43, 0xaa43, 0x64, 0xaa4c, 0xaa4c, 0x64,
    0xaa4d, 0xaa4d, 8, 0xaa60, 0xaa6f, 0x20, 0xaa71, 0xaa73,
    0x20, 0xaa7a, 0xaa7a, 0x20, 0xaa7c, 0xaa7c, 0x64, 0xaa7e,
    0xaa7f, 0x20, 0xaab0, 0xaab0, 0x64, 0xaab2, 0xaab4, 0x64,
    0xaab7, 0xaab8, 0x64, 0xaabe, 0xaabf, 0x64, 0xaac1, 0xaac1,
    0x64, 0xaae0, 0xaaea, 0x20, 0xaaeb, 0xaaeb, 8, 0xaaec,
    0xaaed, 0x64, 0xaaee, 0xaaef, 8, 0xaaf5, 0xaaf5, 8,
    0xaaf6, 0xaaf6, 0x44, 0xabc0, 0xabda, 0x20, 0xabe3, 0xabe4,
    8, 0xabe5, 0xabe5, 0x64, 0xabe6, 0xabe7, 8, 0xabe8,
    0xabe8, 0x64, 0xabe9, 0xabea, 8, 0xabec, 0xabec, 8,
    0xabed, 0xabed, 0x64, 0xac00, 0xac00, 0xc, 0xac01, 0xac1b,
    0xd, 0xac1c, 0xac1c, 0xc, 0xac1d, 0xac37, 0xd, 0xac38,
    0xac38, 0xc, 0xac39, 0xac53, 0xd, 0xac54, 0xac54, 0xc,
    0xac55, 0xac6f, 0xd, 0xac70, 0xac70, 0xc, 0xac71, 0xac8b,
    0xd, 0xac8c, 0xac8c, 0xc, 0xac8d, 0xaca7, 0xd, 0xaca8,
    0xaca8, 0xc, 0xaca9, 0xacc3, 0xd, 0xacc4, 0xacc4, 0xc,
    0xacc5, 0xacdf, 0xd, 0xace0, 0xace0, 0xc, 0xace1, 0xacfb,
    0xd, 0xacfc, 0xacfc, 0xc, 0xacfd, 0xad17, 0xd, 0xad18,
    0xad18, 0xc, 0xad19, 0xad33, 0xd, 0xad34, 0xad34, 0xc,
    0xad35, 0xad4f, 0xd, 0xad50, 0xad50, 0xc, 0xad51, 0xad6b,
    0xd, 0xad6c, 0xad6c, 0xc, 0xad6d, 0xad87, 0xd, 0xad88,
    0xad88, 0xc, 0xad89, 0xada3, 0xd, 0xada4, 0xada4, 0xc,
    0xada5, 0xadbf, 0xd, 0xadc0, 0xadc0, 0xc, 0xadc1, 0xaddb,
    0xd, 0xaddc, 0xaddc, 0xc, 0xaddd, 0xadf7, 0xd, 0xadf8,
    0xadf8, 0xc, 0xadf9, 0xae13, 0xd, 0xae14, 0xae14, 0xc,
    0xae15, 0xae2f, 0xd, 0xae30, 0xae30, 0xc, 0xae31, 0xae4b,
    0xd, 0xae4c, 0xae4c, 0xc, 0xae4d, 0xae67, 0xd, 0xae68,
    0xae68, 0xc, 0xae69, 0xae83, 0xd, 0xae84, 0xae84, 0xc,
    0xae85, 0xae9f, 0xd, 0xaea0, 0xaea0, 0xc, 0xaea1, 0xaebb,
    0xd, 0xaebc, 0xaebc, 0xc, 0xaebd, 0xaed7, 0xd, 0xaed8,
    0xaed8, 0xc, 0xaed9, 0xaef3, 0xd, 0xaef4, 0xaef4, 0xc,
    0xaef5, 0xaf0f, 0xd, 0xaf10, 0xaf10, 0xc, 0xaf11, 0xaf2b,
    0xd, 0xaf2c, 0xaf2c, 0xc, 0xaf2d, 0xaf47, 0xd, 0xaf48,
    0xaf48, 0xc, 0xaf49, 0xaf63, 0xd, 0xaf64, 0xaf64, 0xc,
    0xaf65, 0xaf7f, 0xd, 0xaf80, 0xaf80, 0xc, 0xaf81, 0xaf9b,
    0xd, 0xaf9c, 0xaf9c, 0xc, 0xaf9d, 0xafb7, 0xd, 0xafb8,
    0xafb8, 0xc, 0xafb9, 0xafd3, 0xd, 0xafd4, 0xafd4, 0xc,
    0xafd5, 0xafef, 0xd, 0xaff0, 0xaff0, 0xc, 0xaff1, 0xb00b,
    0xd, 0xb00c, 0xb00c, 0xc, 0xb00d, 0xb027, 0xd, 0xb028,
    0xb028, 0xc, 0xb029, 0xb043, 0xd, 0xb044, 0xb044, 0xc,
    0xb045, 0xb05f, 0xd, 0xb060, 0xb060, 0xc, 0xb061, 0xb07b,
    0xd, 0xb07c, 0xb07c, 0xc, 0xb07d, 0xb097, 0xd, 0xb098,
    0xb098, 0xc, 0xb099, 0xb0b3, 0xd, 0xb0b4, 0xb0b4, 0xc,
    0xb0b5, 0xb0cf, 0xd, 0xb0d0, 0xb0d0, 0xc, 0xb0d1, 0xb0eb,
    0xd, 0xb0ec, 0xb0ec, 0xc, 0xb0ed, 0xb107, 0xd, 0xb108,
    0xb108, 0xc, 0xb109, 0xb123, 0xd, 0xb124, 0xb124, 0xc,
    0xb125, 0xb13f, 0xd, 0xb140, 0xb140, 0xc, 0xb141, 0xb15b,
    0xd, 0xb15c, 0xb15c, 0xc, 0xb15d, 0xb177, 0xd, 0xb178,
    0xb178, 0xc, 0xb179, 0xb193, 0xd, 0xb194, 0xb194, 0xc,
    0xb195, 0xb1af, 0xd, 0xb1b0, 0xb1b0, 0xc, 0xb1b1, 0xb1cb,
    0xd, 0xb1cc, 0xb1cc, 0xc, 0xb1cd, 0xb1e7, 0xd, 0xb1e8,
    0xb1e8, 0xc, 0xb1e9, 0xb203, 0xd, 0xb204, 0xb204, 0xc,
    0xb205, 0xb21f, 0xd, 0xb220, 0xb220, 0xc, 0xb221, 0xb23b,
    0xd, 0xb23c, 0xb23c, 0xc, 0xb23d, 0xb257, 0xd, 0xb258,
    0xb258, 0xc, 0xb259, 0xb273, 0xd, 0xb274, 0xb274, 0xc,
    0xb275, 0xb28f, 0xd, 0xb290, 0xb290, 0xc, 0xb291, 0xb2ab,
    0xd, 0xb2ac, 0xb2ac, 0xc, 0xb2ad, 0xb2c7, 0xd, 0xb2c8,
    0xb2c8, 0xc, 0xb2c9, 0xb2e3, 0xd, 0xb2e4, 0xb2e4, 0xc,
    0xb2e5, 0xb2ff, 0xd, 0xb300, 0xb300, 0xc, 0xb301, 0xb31b,
    0xd, 0xb31c, 0xb31c, 0xc, 0xb31d, 0xb337, 0xd, 0xb338,
    0xb338, 0xc, 0xb339, 0xb353, 0xd, 0xb354, 0xb354, 0xc,
    0xb355, 0xb36f, 0xd, 0xb370, 0xb370, 0xc, 0xb371, 0xb38b,
    0xd, 0xb38c, 0xb38c, 0xc, 0xb38d, 0xb3a7, 0xd, 0xb3a8,
    0xb3a8, 0xc, 0xb3a9, 0xb3c3, 0xd, 0xb3c4, 0xb3c4, 0xc,
    0xb3c5, 0xb3df, 0xd, 0xb3e0, 0xb3e0, 0xc, 0xb3e1, 0xb3fb,
    0xd, 0xb3fc, 0xb3fc, 0xc, 0xb3fd, 0xb417, 0xd, 0xb418,
    0xb418, 0xc, 0xb419, 0xb433, 0xd, 0xb434, 0xb434, 0xc,
    0xb435, 0xb44f, 0xd, 0xb450, 0xb450, 0xc, 0xb451, 0xb46b,
    0xd, 0xb46c, 0xb46c, 0xc, 0xb46d, 0xb487, 0xd, 0xb488,
    0xb488, 0xc, 0xb489, 0xb4a3, 0xd, 0xb4a4, 0xb4a4, 0xc,
    0xb4a5, 0xb4bf, 0xd, 0xb4c0, 0xb4c0, 0xc, 0xb4c1, 0xb4db,
    0xd, 0xb4dc, 0xb4dc, 0xc, 0xb4dd, 0xb4f7, 0xd, 0xb4f8,
    0xb4f8, 0xc, 0xb4f9, 0xb513, 0xd, 0xb514, 0xb514, 0xc,
    0xb515, 0xb52f, 0xd, 0xb530, 0xb530, 0xc, 0xb531, 0xb54b,
    0xd, 0xb54c, 0xb54c, 0xc, 0xb54d, 0xb567, 0xd, 0xb568,
    0xb568, 0xc, 0xb569, 0xb583, 0xd, 0xb584, 0xb584, 0xc,
    0xb585, 0xb59f, 0xd, 0xb5a0, 0xb5a0, 0xc, 0xb5a1, 0xb5bb,
    0xd, 0xb5bc, 0xb5bc, 0xc, 0xb5bd, 0xb5d7, 0xd, 0xb5d8,
    0xb5d8, 0xc, 0xb5d9, 0xb5f3, 0xd, 0xb5f4, 0xb5f4, 0xc,
    0xb5f5, 0xb60f, 0xd, 0xb610, 0xb610, 0xc, 0xb611, 0xb62b,
    0xd, 0xb62c, 0xb62c, 0xc, 0xb62d, 0xb647, 0xd, 0xb648,
    0xb648, 0xc, 0xb649, 0xb663, 0xd, 0xb664, 0xb664, 0xc,
    0xb665, 0xb67f, 0xd, 0xb680, 0xb680, 0xc, 0xb681, 0xb69b,
    0xd, 0xb69c, 0xb69c, 0xc, 0xb69d, 0xb6b7, 0xd, 0xb6b8,
    0xb6b8, 0xc, 0xb6b9, 0xb6d3, 0xd, 0xb6d4, 0xb6d4, 0xc,
    0xb6d5, 0xb6ef, 0xd, 0xb6f0, 0xb6f0, 0xc, 0xb6f1, 0xb70b,
    0xd, 0xb70c, 0xb70c, 0xc, 0xb70d, 0xb727, 0xd, 0xb728,
    0xb728, 0xc, 0xb729, 0xb743, 0xd, 0xb744, 0xb744, 0xc,
    0xb745, 0xb75f, 0xd, 0xb760, 0xb760, 0xc, 0xb761, 0xb77b,
    0xd, 0xb77c, 0xb77c, 0xc, 0xb77d, 0xb797, 0xd, 0xb798,
    0xb798, 0xc, 0xb799, 0xb7b3, 0xd, 0xb7b4, 0xb7b4, 0xc,
    0xb7b5, 0xb7cf, 0xd, 0xb7d0, 0xb7d0, 0xc, 0xb7d1, 0xb7eb,
    0xd, 0xb7ec, 0xb7ec, 0xc, 0xb7ed, 0xb807, 0xd, 0xb808,
    0xb808, 0xc, 0xb809, 0xb823, 0xd, 0xb824, 0xb824, 0xc,
    0xb825, 0xb83f, 0xd, 0xb840, 0xb840, 0xc, 0xb841, 0xb85b,
    0xd, 0xb85c, 0xb85c, 0xc, 0xb85d, 0xb877, 0xd, 0xb878,
    0xb878, 0xc, 0xb879, 0xb893, 0xd, 0xb894, 0xb894, 0xc,
    0xb895, 0xb8af, 0xd, 0xb8b0, 0xb8b0, 0xc, 0xb8b1, 0xb8cb,
    0xd, 0xb8cc, 0xb8cc, 0xc, 0xb8cd, 0xb8e7, 0xd, 0xb8e8,
    0xb8e8, 0xc, 0xb8e9, 0xb903, 0xd, 0xb904, 0xb904, 0xc,
    0xb905, 0xb91f, 0xd, 0xb920, 0xb920, 0xc, 0xb921, 0xb93b,
    0xd, 0xb93c, 0xb93c, 0xc, 0xb93d, 0xb957, 0xd, 0xb958,
    0xb958, 0xc, 0xb959, 0xb973, 0xd, 0xb974, 0xb974, 0xc,
    0xb975, 0xb98f, 0xd, 0xb990, 0xb990, 0xc, 0xb991, 0xb9ab,
    0xd, 0xb9ac, 0xb9ac, 0xc, 0xb9ad, 0xb9c7, 0xd, 0xb9c8,
    0xb9c8, 0xc, 0xb9c9, 0xb9e3, 0xd, 0xb9e4, 0xb9e4, 0xc,
    0xb9e5, 0xb9ff, 0xd, 0xba00, 0xba00, 0xc, 0xba01, 0xba1b,
    0xd, 0xba1c, 0xba1c, 0xc, 0xba1d, 0xba37, 0xd, 0xba38,
    0xba38, 0xc, 0xba39, 0xba53, 0xd, 0xba54, 0xba54, 0xc,
    0xba55, 0xba6f, 0xd, 0xba70, 0xba70, 0xc, 0xba71, 0xba8b,
    0xd, 0xba8c, 0xba8c, 0xc, 0xba8d, 0xbaa7, 0xd, 0xbaa8,
    0xbaa8, 0xc, 0xbaa9, 0xbac3, 0xd, 0xbac4, 0xbac4, 0xc,
    0xbac5, 0xbadf, 0xd, 0xbae0, 0xbae0, 0xc, 0xbae1, 0xbafb,
    0xd, 0xbafc, 0xbafc, 0xc, 0xbafd, 0xbb17, 0xd, 0xbb18,
    0xbb18, 0xc, 0xbb19, 0xbb33, 0xd, 0xbb34, 0xbb34, 0xc,
    0xbb35, 0xbb4f, 0xd, 0xbb50, 0xbb50, 0xc, 0xbb51, 0xbb6b,
    0xd, 0xbb6c, 0xbb6c, 0xc, 0xbb6d, 0xbb87, 0xd, 0xbb88,
    0xbb88, 0xc, 0xbb89, 0xbba3, 0xd, 0xbba4, 0xbba4, 0xc,
    0xbba5, 0xbbbf, 0xd, 0xbbc0, 0xbbc0, 0xc, 0xbbc1, 0xbbdb,
    0xd, 0xbbdc, 0xbbdc, 0xc, 0xbbdd, 0xbbf7, 0xd, 0xbbf8,
    0xbbf8, 0xc, 0xbbf9, 0xbc13, 0xd, 0xbc14, 0xbc14, 0xc,
    0xbc15, 0xbc2f, 0xd, 0xbc30, 0xbc30, 0xc, 0xbc31, 0xbc4b,
    0xd, 0xbc4c, 0xbc4c, 0xc, 0xbc4d, 0xbc67, 0xd, 0xbc68,
    0xbc68, 0xc, 0xbc69, 0xbc83, 0xd, 0xbc84, 0xbc84, 0xc,
    0xbc85, 0xbc9f, 0xd, 0xbca0, 0xbca0, 0xc, 0xbca1, 0xbcbb,
    0xd, 0xbcbc, 0xbcbc, 0xc, 0xbcbd, 0xbcd7, 0xd, 0xbcd8,
    0xbcd8, 0xc, 0xbcd9, 0xbcf3, 0xd, 0xbcf4, 0xbcf4, 0xc,
    0xbcf5, 0xbd0f, 0xd, 0xbd10, 0xbd10, 0xc, 0xbd11, 0xbd2b,
    0xd, 0xbd2c, 0xbd2c, 0xc, 0xbd2d, 0xbd47, 0xd, 0xbd48,
    0xbd48, 0xc, 0xbd49, 0xbd63, 0xd, 0xbd64, 0xbd64, 0xc,
    0xbd65, 0xbd7f, 0xd, 0xbd80, 0xbd80, 0xc, 0xbd81, 0xbd9b,
    0xd, 0xbd9c, 0xbd9c, 0xc, 0xbd9d, 0xbdb7, 0xd, 0xbdb8,
    0xbdb8, 0xc, 0xbdb9, 0xbdd3, 0xd, 0xbdd4, 0xbdd4, 0xc,
    0xbdd5, 0xbdef, 0xd, 0xbdf0, 0xbdf0, 0xc, 0xbdf1, 0xbe0b,
    0xd, 0xbe0c, 0xbe0c, 0xc, 0xbe0d, 0xbe27, 0xd, 0xbe28,
    0xbe28, 0xc, 0xbe29, 0xbe43, 0xd, 0xbe44, 0xbe44, 0xc,
    0xbe45, 0xbe5f, 0xd, 0xbe60, 0xbe60, 0xc, 0xbe61, 0xbe7b,
    0xd, 0xbe7c, 0xbe7c, 0xc, 0xbe7d, 0xbe97, 0xd, 0xbe98,
    0xbe98, 0xc, 0xbe99, 0xbeb3, 0xd, 0xbeb4, 0xbeb4, 0xc,
    0xbeb5, 0xbecf, 0xd, 0xbed0, 0xbed0, 0xc, 0xbed1, 0xbeeb,
    0xd, 0xbeec, 0xbeec, 0xc, 0xbeed, 0xbf07, 0xd, 0xbf08,
    0xbf08, 0xc, 0xbf09, 0xbf23, 0xd, 0xbf24, 0xbf24, 0xc,
    0xbf25, 0xbf3f, 0xd, 0xbf40, 0xbf40, 0xc, 0xbf41, 0xbf5b,
    0xd, 0xbf5c, 0xbf5c, 0xc, 0xbf5d, 0xbf77, 0xd, 0xbf78,
    0xbf78, 0xc, 0xbf79, 0xbf93, 0xd, 0xbf94, 0xbf94, 0xc,
    0xbf95, 0xbfaf, 0xd, 0xbfb0, 0xbfb0, 0xc, 0xbfb1, 0xbfcb,
    0xd, 0xbfcc, 0xbfcc, 0xc, 0xbfcd, 0xbfe7, 0xd, 0xbfe8,
    0xbfe8, 0xc, 0xbfe9, 0xc003, 0xd, 0xc004, 0xc004, 0xc,
    0xc005, 0xc01f, 0xd, 0xc020, 0xc020, 0xc, 0xc021, 0xc03b,
    0xd, 0xc03c, 0xc03c, 0xc, 0xc03d, 0xc057, 0xd, 0xc058,
    0xc058, 0xc, 0xc059, 0xc073, 0xd, 0xc074, 0xc074, 0xc,
    0xc075, 0xc08f, 0xd, 0xc090, 0xc090, 0xc, 0xc091, 0xc0ab,
    0xd, 0xc0ac, 0xc0ac, 0xc, 0xc0ad, 0xc0c7, 0xd, 0xc0c8,
    0xc0c8, 0xc, 0xc0c9, 0xc0e3, 0xd, 0xc0e4, 0xc0e4, 0xc,
    0xc0e5, 0xc0ff, 0xd, 0xc100, 0xc100, 0xc, 0xc101, 0xc11b,
    0xd, 0xc11c, 0xc11c, 0xc, 0xc11d, 0xc137, 0xd, 0xc138,
    0xc138, 0xc, 0xc139, 0xc153, 0xd, 0xc154, 0xc154, 0xc,
    0xc155, 0xc16f, 0xd, 0xc170, 0xc170, 0xc, 0xc171, 0xc18b,
    0xd, 0xc18c, 0xc18c, 0xc, 0xc18d, 0xc1a7, 0xd, 0xc1a8,
    0xc1a8, 0xc, 0xc1a9, 0xc1c3, 0xd, 0xc1c4, 0xc1c4, 0xc,
    0xc1c5, 0xc1df, 0xd, 0xc1e0, 0xc1e0, 0xc, 0xc1e1, 0xc1fb,
    0xd, 0xc1fc, 0xc1fc, 0xc, 0xc1fd, 0xc217, 0xd, 0xc218,
    0xc218, 0xc, 0xc219, 0xc233, 0xd, 0xc234, 0xc234, 0xc,
    0xc235, 0xc24f, 0xd, 0xc250, 0xc250, 0xc, 0xc251, 0xc26b,
    0xd, 0xc26c, 0xc26c, 0xc, 0xc26d, 0xc287, 0xd, 0xc288,
    0xc288, 0xc, 0xc289, 0xc2a3, 0xd, 0xc2a4, 0xc2a4, 0xc,
    0xc2a5, 0xc2bf, 0xd, 0xc2c0, 0xc2c0, 0xc, 0xc2c1, 0xc2db,
    0xd, 0xc2dc, 0xc2dc, 0xc, 0xc2dd, 0xc2f7, 0xd, 0xc2f8,
    0xc2f8, 0xc, 0xc2f9, 0xc313, 0xd, 0xc314, 0xc314, 0xc,
    0xc315, 0xc32f, 0xd, 0xc330, 0xc330, 0xc, 0xc331, 0xc34b,
    0xd, 0xc34c, 0xc34c, 0xc, 0xc34d, 0xc367, 0xd, 0xc368,
    0xc368, 0xc, 0xc369, 0xc383, 0xd, 0xc384, 0xc384, 0xc,
    0xc385, 0xc39f, 0xd, 0xc3a0, 0xc3a0, 0xc, 0xc3a1, 0xc3bb,
    0xd, 0xc3bc, 0xc3bc, 0xc, 0xc3bd, 0xc3d7, 0xd, 0xc3d8,
    0xc3d8, 0xc, 0xc3d9, 0xc3f3, 0xd, 0xc3f4, 0xc3f4, 0xc,
    0xc3f5, 0xc40f, 0xd, 0xc410, 0xc410, 0xc, 0xc411, 0xc42b,
    0xd, 0xc42c, 0xc42c, 0xc, 0xc42d, 0xc447, 0xd, 0xc448,
    0xc448, 0xc, 0xc449, 0xc463, 0xd, 0xc464, 0xc464, 0xc,
    0xc465, 0xc47f, 0xd, 0xc480, 0xc480, 0xc, 0xc481, 0xc49b,
    0xd, 0xc49c, 0xc49c, 0xc, 0xc49d, 0xc4b7, 0xd, 0xc4b8,
    0xc4b8, 0xc, 0xc4b9, 0xc4d3, 0xd, 0xc4d4, 0xc4d4, 0xc,
    0xc4d5, 0xc4ef, 0xd, 0xc4f0, 0xc4f0, 0xc, 0xc4f1, 0xc50b,
    0xd, 0xc50c, 0xc50c, 0xc, 0xc50d, 0xc527, 0xd, 0xc528,
    0xc528, 0xc, 0xc529, 0xc543, 0xd, 0xc544, 0xc544, 0xc,
    0xc545, 0xc55f, 0xd, 0xc560, 0xc560, 0xc, 0xc561, 0xc57b,
    0xd, 0xc57c, 0xc57c, 0xc, 0xc57d, 0xc597, 0xd, 0xc598,
    0xc598, 0xc, 0xc599, 0xc5b3, 0xd, 0xc5b4, 0xc5b4, 0xc,
    0xc5b5, 0xc5cf, 0xd, 0xc5d0, 0xc5d0, 0xc, 0xc5d1, 0xc5eb,
    0xd, 0xc5ec, 0xc5ec, 0xc, 0xc5ed, 0xc607, 0xd, 0xc608,
    0xc608, 0xc, 0xc609, 0xc623, 0xd, 0xc624, 0xc624, 0xc,
    0xc625, 0xc63f, 0xd, 0xc640, 0xc640, 0xc, 0xc641, 0xc65b,
    0xd, 0xc65c, 0xc65c, 0xc, 0xc65d, 0xc677, 0xd, 0xc678,
    0xc678, 0xc, 0xc679, 0xc693, 0xd, 0xc694, 0xc694, 0xc,
    0xc695, 0xc6af, 0xd, 0xc6b0, 0xc6b0, 0xc, 0xc6b1, 0xc6cb,
    0xd, 0xc6cc, 0xc6cc, 0xc, 0xc6cd, 0xc6e7, 0xd, 0xc6e8,
    0xc6e8, 0xc, 0xc6e9, 0xc703, 0xd, 0xc704, 0xc704, 0xc,
    0xc705, 0xc71f, 0xd, 0xc720, 0xc720, 0xc, 0xc721, 0xc73b,
    0xd, 0xc73c, 0xc73c, 0xc, 0xc73d, 0xc757, 0xd, 0xc758,
    0xc758, 0xc, 0xc759, 0xc773, 0xd, 0xc774, 0xc774, 0xc,
    0xc775, 0xc78f, 0xd, 0xc790, 0xc790, 0xc, 0xc791, 0xc7ab,
    0xd, 0xc7ac, 0xc7ac, 0xc, 0xc7ad, 0xc7c7, 0xd, 0xc7c8,
    0xc7c8, 0xc, 0xc7c9, 0xc7e3, 0xd, 0xc7e4, 0xc7e4, 0xc,
    0xc7e5, 0xc7ff, 0xd, 0xc800, 0xc800, 0xc, 0xc801, 0xc81b,
    0xd, 0xc81c, 0xc81c, 0xc, 0xc81d, 0xc837, 0xd, 0xc838,
    0xc838, 0xc, 0xc839, 0xc853, 0xd, 0xc854, 0xc854, 0xc,
    0xc855, 0xc86f, 0xd, 0xc870, 0xc870, 0xc, 0xc871, 0xc88b,
    0xd, 0xc88c, 0xc88c, 0xc, 0xc88d, 0xc8a7, 0xd, 0xc8a8,
    0xc8a8, 0xc, 0xc8a9, 0xc8c3, 0xd, 0xc8c4, 0xc8c4, 0xc,
    0xc8c5, 0xc8df, 0xd, 0xc8e0, 0xc8e0, 0xc, 0xc8e1, 0xc8fb,
    0xd, 0xc8fc, 0xc8fc, 0xc, 0xc8fd, 0xc917, 0xd, 0xc918,
    0xc918, 0xc, 0xc919, 0xc933, 0xd, 0xc934, 0xc934, 0xc,
    0xc935, 0xc94f, 0xd, 0xc950, 0xc950, 0xc, 0xc951, 0xc96b,
    0xd, 0xc96c, 0xc96c, 0xc, 0xc96d, 0xc987, 0xd, 0xc988,
    0xc988, 0xc, 0xc989, 0xc9a3, 0xd, 0xc9a4, 0xc9a4, 0xc,
    0xc9a5, 0xc9bf, 0xd, 0xc9c0, 0xc9c0, 0xc, 0xc9c1, 0xc9db,
    0xd, 0xc9dc, 0xc9dc, 0xc, 0xc9dd, 0xc9f7, 0xd, 0xc9f8,
    0xc9f8, 0xc, 0xc9f9, 0xca13, 0xd, 0xca14, 0xca14, 0xc,
    0xca15, 0xca2f, 0xd, 0xca30, 0xca30, 0xc, 0xca31, 0xca4b,
    0xd, 0xca4c, 0xca4c, 0xc, 0xca4d, 0xca67, 0xd, 0xca68,
    0xca68, 0xc, 0xca69, 0xca83, 0xd, 0xca84, 0xca84, 0xc,
    0xca85, 0xca9f, 0xd, 0xcaa0, 0xcaa0, 0xc, 0xcaa1, 0xcabb,
    0xd, 0xcabc, 0xcabc, 0xc, 0xcabd, 0xcad7, 0xd, 0xcad8,
    0xcad8, 0xc, 0xcad9, 0xcaf3, 0xd, 0xcaf4, 0xcaf4, 0xc,
    0xcaf5, 0xcb0f, 0xd, 0xcb10, 0xcb10, 0xc, 0xcb11, 0xcb2b,
    0xd, 0xcb2c, 0xcb2c, 0xc, 0xcb2d, 0xcb47, 0xd, 0xcb48,
    0xcb48, 0xc, 0xcb49, 0xcb63, 0xd, 0xcb64, 0xcb64, 0xc,
    0xcb65, 0xcb7f, 0xd, 0xcb80, 0xcb80, 0xc, 0xcb81, 0xcb9b,
    0xd, 0xcb9c, 0xcb9c, 0xc, 0xcb9d, 0xcbb7, 0xd, 0xcbb8,
    0xcbb8, 0xc, 0xcbb9, 0xcbd3, 0xd, 0xcbd4, 0xcbd4, 0xc,
    0xcbd5, 0xcbef, 0xd, 0xcbf0, 0xcbf0, 0xc, 0xcbf1, 0xcc0b,
    0xd, 0xcc0c, 0xcc0c, 0xc, 0xcc0d, 0xcc27, 0xd, 0xcc28,
    0xcc28, 0xc, 0xcc29, 0xcc43, 0xd, 0xcc44, 0xcc44, 0xc,
    0xcc45, 0xcc5f, 0xd, 0xcc60, 0xcc60, 0xc, 0xcc61, 0xcc7b,
    0xd, 0xcc7c, 0xcc7c, 0xc, 0xcc7d, 0xcc97, 0xd, 0xcc98,
    0xcc98, 0xc, 0xcc99, 0xccb3, 0xd, 0xccb4, 0xccb4, 0xc,
    0xccb5, 0xcccf, 0xd, 0xccd0, 0xccd0, 0xc, 0xccd1, 0xcceb,
    0xd, 0xccec, 0xccec, 0xc, 0xcced, 0xcd07, 0xd, 0xcd08,
    0xcd08, 0xc, 0xcd09, 0xcd23, 0xd, 0xcd24, 0xcd24, 0xc,
    0xcd25, 0xcd3f, 0xd, 0xcd40, 0xcd40, 0xc, 0xcd41, 0xcd5b,
    0xd, 0xcd5c, 0xcd5c, 0xc, 0xcd5d, 0xcd77, 0xd, 0xcd78,
    0xcd78, 0xc, 0xcd79, 0xcd93, 0xd, 0xcd94, 0xcd94, 0xc,
    0xcd95, 0xcdaf, 0xd, 0xcdb0, 0xcdb0, 0xc, 0xcdb1, 0xcdcb,
    0xd, 0xcdcc, 0xcdcc, 0xc, 0xcdcd, 0xcde7, 0xd, 0xcde8,
    0xcde8, 0xc, 0xcde9, 0xce03, 0xd, 0xce04, 0xce04, 0xc,
    0xce05, 0xce1f, 0xd, 0xce20, 0xce20, 0xc, 0xce21, 0xce3b,
    0xd, 0xce3c, 0xce3c, 0xc, 0xce3d, 0xce57, 0xd, 0xce58,
    0xce58, 0xc, 0xce59, 0xce73, 0xd, 0xce74, 0xce74, 0xc,
    0xce75, 0xce8f, 0xd, 0xce90, 0xce90, 0xc, 0xce91, 0xceab,
    0xd, 0xceac, 0xceac, 0xc, 0xcead, 0xcec7, 0xd, 0xcec8,
    0xcec8, 0xc, 0xcec9, 0xcee3, 0xd, 0xcee4, 0xcee4, 0xc,
    0xcee5, 0xceff, 0xd, 0xcf00, 0xcf00, 0xc, 0xcf01, 0xcf1b,
    0xd, 0xcf1c, 0xcf1c, 0xc, 0xcf1d, 0xcf37, 0xd, 0xcf38,
    0xcf38, 0xc, 0xcf39, 0xcf53, 0xd, 0xcf54, 0xcf54, 0xc,
    0xcf55, 0xcf6f, 0xd, 0xcf70, 0xcf70, 0xc, 0xcf71, 0xcf8b,
    0xd, 0xcf8c, 0xcf8c, 0xc, 0xcf8d, 0xcfa7, 0xd, 0xcfa8,
    0xcfa8, 0xc, 0xcfa9, 0xcfc3, 0xd, 0xcfc4, 0xcfc4, 0xc,
    0xcfc5, 0xcfdf, 0xd, 0xcfe0, 0xcfe0, 0xc, 0xcfe1, 0xcffb,
    0xd, 0xcffc, 0xcffc, 0xc, 0xcffd, 0xd017, 0xd, 0xd018,
    0xd018, 0xc, 0xd019, 0xd033, 0xd, 0xd034, 0xd034, 0xc,
    0xd035, 0xd04f, 0xd, 0xd050, 0xd050, 0xc, 0xd051, 0xd06b,
    0xd, 0xd06c, 0xd06c, 0xc, 0xd06d, 0xd087, 0xd, 0xd088,
    0xd088, 0xc, 0xd089, 0xd0a3, 0xd, 0xd0a4, 0xd0a4, 0xc,
    0xd0a5, 0xd0bf, 0xd, 0xd0c0, 0xd0c0, 0xc, 0xd0c1, 0xd0db,
    0xd, 0xd0dc, 0xd0dc, 0xc, 0xd0dd, 0xd0f7, 0xd, 0xd0f8,
    0xd0f8, 0xc, 0xd0f9, 0xd113, 0xd, 0xd114, 0xd114, 0xc,
    0xd115, 0xd12f, 0xd, 0xd130, 0xd130, 0xc, 0xd131, 0xd14b,
    0xd, 0xd14c, 0xd14c, 0xc, 0xd14d, 0xd167, 0xd, 0xd168,
    0xd168, 0xc, 0xd169, 0xd183, 0xd, 0xd184, 0xd184, 0xc,
    0xd185, 0xd19f, 0xd, 0xd1a0, 0xd1a0, 0xc, 0xd1a1, 0xd1bb,
    0xd, 0xd1bc, 0xd1bc, 0xc, 0xd1bd, 0xd1d7, 0xd, 0xd1d8,
    0xd1d8, 0xc, 0xd1d9, 0xd1f3, 0xd, 0xd1f4, 0xd1f4, 0xc,
    0xd1f5, 0xd20f, 0xd, 0xd210, 0xd210, 0xc, 0xd211, 0xd22b,
    0xd, 0xd22c, 0xd22c, 0xc, 0xd22d, 0xd247, 0xd, 0xd248,
    0xd248, 0xc, 0xd249, 0xd263, 0xd, 0xd264, 0xd264, 0xc,
    0xd265, 0xd27f, 0xd, 0xd280, 0xd280, 0xc, 0xd281, 0xd29b,
    0xd, 0xd29c, 0xd29c, 0xc, 0xd29d, 0xd2b7, 0xd, 0xd2b8,
    0xd2b8, 0xc, 0xd2b9, 0xd2d3, 0xd, 0xd2d4, 0xd2d4, 0xc,
    0xd2d5, 0xd2ef, 0xd, 0xd2f0, 0xd2f0, 0xc, 0xd2f1, 0xd30b,
    0xd, 0xd30c, 0xd30c, 0xc, 0xd30d, 0xd327, 0xd, 0xd328,
    0xd328, 0xc, 0xd329, 0xd343, 0xd, 0xd344, 0xd344, 0xc,
    0xd345, 0xd35f, 0xd, 0xd360, 0xd360, 0xc, 0xd361, 0xd37b,
    0xd, 0xd37c, 0xd37c, 0xc, 0xd37d, 0xd397, 0xd, 0xd398,
    0xd398, 0xc, 0xd399, 0xd3b3, 0xd, 0xd3b4, 0xd3b4, 0xc,
    0xd3b5, 0xd3cf, 0xd, 0xd3d0, 0xd3d0, 0xc, 0xd3d1, 0xd3eb,
    0xd, 0xd3ec, 0xd3ec, 0xc, 0xd3ed, 0xd407, 0xd, 0xd408,
    0xd408, 0xc, 0xd409, 0xd423, 0xd, 0xd424, 0xd424, 0xc,
    0xd425, 0xd43f, 0xd, 0xd440, 0xd440, 0xc, 0xd441, 0xd45b,
    0xd, 0xd45c, 0xd45c, 0xc, 0xd45d, 0xd477, 0xd, 0xd478,
    0xd478, 0xc, 0xd479, 0xd493, 0xd, 0xd494, 0xd494, 0xc,
    0xd495, 0xd4af, 0xd, 0xd4b0, 0xd4b0, 0xc, 0xd4b1, 0xd4cb,
    0xd, 0xd4cc, 0xd4cc, 0xc, 0xd4cd, 0xd4e7, 0xd, 0xd4e8,
    0xd4e8, 0xc, 0xd4e9, 0xd503, 0xd, 0xd504, 0xd504, 0xc,
    0xd505, 0xd51f, 0xd, 0xd520, 0xd520, 0xc, 0xd521, 0xd53b,
    0xd, 0xd53c, 0xd53c, 0xc, 0xd53d, 0xd557, 0xd, 0xd558,
    0xd558, 0xc, 0xd559, 0xd573, 0xd, 0xd574, 0xd574, 0xc,
    0xd575, 0xd58f, 0xd, 0xd590, 0xd590, 0xc, 0xd591, 0xd5ab,
    0xd, 0xd5ac, 0xd5ac, 0xc, 0xd5ad, 0xd5c7, 0xd, 0xd5c8,
    0xd5c8, 0xc, 0xd5c9, 0xd5e3, 0xd, 0xd5e4, 0xd5e4, 0xc,
    0xd5e5, 0xd5ff, 0xd, 0xd600, 0xd600, 0xc, 0xd601, 0xd61b,
    0xd, 0xd61c, 0xd61c, 0xc, 0xd61d, 0xd637, 0xd, 0xd638,
    0xd638, 0xc, 0xd639, 0xd653, 0xd, 0xd654, 0xd654, 0xc,
    0xd655, 0xd66f, 0xd, 0xd670, 0xd670, 0xc, 0xd671, 0xd68b,
    0xd, 0xd68c, 0xd68c, 0xc, 0xd68d, 0xd6a7, 0xd, 0xd6a8,
    0xd6a8, 0xc, 0xd6a9, 0xd6c3, 0xd, 0xd6c4, 0xd6c4, 0xc,
    0xd6c5, 0xd6df, 0xd, 0xd6e0, 0xd6e0, 0xc, 0xd6e1, 0xd6fb,
    0xd, 0xd6fc, 0xd6fc, 0xc, 0xd6fd, 0xd717, 0xd, 0xd718,
    0xd718, 0xc, 0xd719, 0xd733, 0xd, 0xd734, 0xd734, 0xc,
    0xd735, 0xd74f, 0xd, 0xd750, 0xd750, 0xc, 0xd751, 0xd76b,
    0xd, 0xd76c, 0xd76c, 0xc, 0xd76d, 0xd787, 0xd, 0xd788,
    0xd788, 0xc, 0xd789, 0xd7a3, 0xd, 0xd7b0, 0xd7c6, 0xa,
    0xd7cb, 0xd7fb, 0xb, 0xfb1e, 0xfb1e, 0x64, 0xfe00, 0xfe0f,
    0x64, 0xfe20, 0xfe2f, 0x64, 0xfeff, 0xfeff, 3, 0xff9e,
    0xff9f, 0x64, 0xfff0, 0xfff8, 3, 0xfff9, 0xfffb, 3,
    0x101fd, 0x101fd, 0x64, 0x102e0, 0x102e0, 0x64, 0x10376, 0x1037a,
    0x64, 0x10a00, 0x10a00, 0x20, 0x10a01, 0x10a03, 0x64, 0x10a05,
    0x10a06, 0x64, 0x10a0c, 0x10a0f, 0x64, 0x10a10, 0x10a13, 0x20,
    0x10a15, 0x10a17, 0x20, 0x10a19, 0x10a35, 0x20, 0x10a38, 0x10a3a,
    0x64, 0x10a3f, 0x10a3f, 0x44, 0x10ae5, 0x10ae6, 0x64, 0x10d24,
    0x10d27, 0x64, 0x10d69, 0x10d6d, 0x64, 0x10eab, 0x10eac, 0x64,
    0x10efa, 0x10eff, 0x64, 0x10f46, 0x10f50, 0x64, 0x10f82, 0x10f85,
    0x64, 0x11000, 0x11000, 8, 0x11001, 0x11001, 0x64, 0x11002,
    0x11002, 8, 0x11038, 0x11046, 0x64, 0x11070, 0x11070, 0x64,
    0x11073, 0x11074, 0x64, 0x1107f, 0x11081, 0x64, 0x11082, 0x11082,
    8, 0x110b0, 0x110b2, 8, 0x110b3, 0x110b6, 0x64, 0x110b7,
    0x110b8, 8, 0x110b9, 0x110ba, 0x64, 0x110bd, 0x110bd, 7,
    0x110c2, 0x110c2, 0x64, 0x110cd, 0x110cd, 7, 0x11100, 0x11102,
    0x64, 0x11103, 0x11126, 0x20, 0x11127, 0x1112b, 0x64, 0x1112c,
    0x1112c, 8, 0x1112d, 0x11132, 0x64, 0x11133, 0x11133, 0x44,
    0x11134, 0x11134, 0x64, 0x11144, 0x11144, 0x20, 0x11145, 0x11146,
    8, 0x11147, 0x11147, 0x20, 0x11173, 0x11173, 0x64, 0x11180,
    0x11181, 0x64, 0x11182, 0x11182, 8, 0x111b3, 0x111b5, 8,
    0x111b6, 0x111be, 0x64, 0x111bf, 0x111bf, 8, 0x111c0, 0x111c0,
    0x64, 0x111c2, 0x111c3, 7, 0x111c9, 0x111cc, 0x64, 0x111ce,
    0x111ce, 8, 0x111cf, 0x111cf, 0x64, 0x1122c, 0x1122e, 8,
    0x1122f, 0x11231, 0x64, 0x11232, 0x11233, 8, 0x11234, 0x11234,
    0x64, 0x11235, 0x11235, 0x64, 0x11236, 0x11237, 0x64, 0x1123e,
    0x1123e, 0x64, 0x11241, 0x11241, 0x64, 0x112df, 0x112df, 0x64,
    0x112e0, 0x112e2, 8, 0x112e3, 0x112ea, 0x64, 0x11300, 0x11301,
    0x64, 0x11302, 0x11303, 8, 0x1133b, 0x1133c, 0x64, 0x1133e,
    0x1133e, 0x64, 0x1133f, 0x1133f, 8, 0x11340, 0x11340, 0x64,
    0x11341, 0x11344, 8, 0x11347, 0x11348, 8, 0x1134b, 0x1134c,
    8, 0x1134d, 0x1134d, 0x64, 0x11357, 0x11357, 0x64, 0x11362,
    0x11363, 8, 0x11366, 0x1136c, 0x64, 0x11370, 0x11374, 0x64,
    0x11380, 0x11389, 0x20, 0x1138b, 0x1138b, 0x20, 0x1138e, 0x1138e,
    0x20, 0x11390, 0x113b5, 0x20, 0x113b8, 0x113b8, 0x64, 0x113b9,
    0x113ba, 8, 0x113bb, 0x113c0, 0x64, 0x113c2, 0x113c2, 0x64,
    0x113c5, 0x113c5, 0x64, 0x113c7, 0x113c9, 0x64, 0x113ca, 0x113ca,
    8, 0x113cc, 0x113cd, 8, 0x113ce, 0x113ce, 0x64, 0x113cf,
    0x113cf, 0x64, 0x113d0, 0x113d0, 0x44, 0x113d1, 0x113d1, 7,
    0x113d2, 0x113d2, 0x64, 0x113e1, 0x113e2, 0x64, 0x11435, 0x11437,
    8, 0x11438, 0x1143f, 0x64, 0x11440, 0x11441, 8, 0x11442,
    0x11444, 0x64, 0x11445, 0x11445, 8, 0x11446, 0x11446, 0x64,
    0x1145e, 0x1145e, 0x64, 0x114b0, 0x114b0, 0x64, 0x114b1, 0x114b2,
    8, 0x114b3, 0x114b8, 0x64, 0x114b9, 0x114b9, 8, 0x114ba,
    0x114ba, 0x64, 0x114bb, 0x114bc, 8, 0x114bd, 0x114bd, 0x64,
    0x114be, 0x114be, 8, 0x114bf, 0x114c0, 0x64, 0x114c1, 0x114c1,
    8, 0x114c2, 0x114c3, 0x64, 0x115af, 0x115af, 0x64, 0x115b0,
    0x115b1, 8, 0x115b2, 0x115b5, 0x64, 0x115b8, 0x115bb, 8,
    0x115bc, 0x115bd, 0x64, 0x115be, 0x115be, 8, 0x115bf, 0x115c0,
    0x64, 0x115dc, 0x115dd, 0x64, 0x11630, 0x11632, 8, 0x11633,
    0x1163a, 0x64, 0x1163b, 0x1163c, 8, 0x1163d, 0x1163d, 0x64,
    0x1163e, 0x1163e, 8, 0x1163f, 0x11640, 0x64, 0x116ab, 0x116ab,
    0x64, 0x116ac, 0x116ac, 8, 0x116ad, 0x116ad, 0x64, 0x116ae,
    0x116af, 8, 0x116b0, 0x116b5, 0x64, 0x116b6, 0x116b6, 0x64,
    0x116b7, 0x116b7, 0x64, 0x1171d, 0x1171d, 0x64, 0x1171e, 0x1171e,
    8, 0x1171f, 0x1171f, 0x64, 0x11722, 0x11725, 0x64, 0x11726,
    0x11726, 8, 0x11727, 0x1172b, 0x64, 0x1182c, 0x1182e, 8,
    0x1182f, 0x11837, 0x64, 0x11838, 0x11838, 8, 0x11839, 0x1183a,
    0x64, 0x11900, 0x11906, 0x20, 0x11909, 0x11909, 0x20, 0x1190c,
    0x11913, 0x20, 0x11915, 0x11916, 0x20, 0x11918, 0x1192f, 0x20,
    0x11930, 0x11930, 0x64, 0x11931, 0x11935, 8, 0x11937, 0x11938,
    8, 0x1193b, 0x1193c, 0x64, 0x1193d, 0x1193d, 0x64, 0x1193e,
    0x1193e, 0x44, 0x1193f, 0x1193f, 7, 0x11940, 0x11940, 8,
    0x11941, 0x11941, 7, 0x11942, 0x11942, 8, 0x11943, 0x11943,
    0x64, 0x119d1, 0x119d3, 8, 0x119d4, 0x119d7, 0x64, 0x119da,
    0x119db, 0x64, 0x119dc, 0x119df, 8, 0x119e0, 0x119e0, 0x64,
    0x119e4, 0x119e4, 8, 0x11a00, 0x11a00, 0x20, 0x11a01, 0x11a0a,
    0x64, 0x11a0b, 0x11a32, 0x20, 0x11a33, 0x11a38, 0x64, 0x11a39,
    0x11a39, 8, 0x11a3b, 0x11a3e, 0x64, 0x11a47, 0x11a47, 0x44,
    0x11a50, 0x11a50, 0x20, 0x11a51, 0x11a56, 0x64, 0x11a57, 0x11a58,
    8, 0x11a59, 0x11a5b, 0x64, 0x11a5c, 0x11a83, 0x20, 0x11a84,
    0x11a89, 7, 0x11a8a, 0x11a96, 0x64, 0x11a97, 0x11a97, 8,
    0x11a98, 0x11a98, 0x64, 0x11a99, 0x11a99, 0x44, 0x11b60, 0x11b60,
    0x64, 0x11b61, 0x11b61, 8, 0x11b62, 0x11b64, 0x64, 0x11b65,
    0x11b65, 8, 0x11b66, 0x11b66, 0x64, 0x11b67, 0x11b67, 8,
    0x11c2f, 0x11c2f, 8, 0x11c30, 0x11c36, 0x64, 0x11c38, 0x11c3d,
    0x64, 0x11c3e, 0x11c3e, 8, 0x11c3f, 0x11c3f, 0x64, 0x11c92,
    0x11ca7, 0x64, 0x11ca9, 0x11ca9, 8, 0x11caa, 0x11cb0, 0x64,
    0x11cb1, 0x11cb1, 8, 0x11cb2, 0x11cb3, 0x64, 0x11cb4, 0x11cb4,
    8, 0x11cb5, 0x11cb6, 0x64, 0x11d31, 0x11d36, 0x64, 0x11d3a,
    0x11d3a, 0x64, 0x11d3c, 0x11d3d, 0x64, 0x11d3f, 0x11d45, 0x64,
    0x11d46, 0x11d46, 7, 0x11d47, 0x11d47, 0x64, 0x11d8a, 0x11d8e,
    8, 0x11d90, 0x11d91, 0x64, 0x11d93, 0x11d94, 8, 0x11d95,
    0x11d95, 0x64, 0x11d96, 0x11d96, 8, 0x11d97, 0x11d97, 0x64,
    0x11ef3, 0x11ef4, 0x64, 0x11ef5, 0x11ef6, 8, 0x11f00, 0x11f01,
    0x64, 0x11f02, 0x11f02, 7, 0x11f03, 0x11f03, 8, 0x11f04,
    0x11f10, 0x20, 0x11f12, 0x11f33, 0x20, 0x11f34, 0x11f35, 8,
    0x11f36, 0x11f3a, 0x64, 0x11f3e, 0x11f3f, 8, 0x11f40, 0x11f40,
    0x64, 0x11f41, 0x11f41, 0x64, 0x11f42, 0x11f42, 0x44, 0x11f5a,
    0x11f5a, 0x64, 0x13430, 0x1343f, 3, 0x13440, 0x13440, 0x64,
    0x13447, 0x13455, 0x64, 0x1611e, 0x16129, 0x64, 0x1612a, 0x1612c,
    8, 0x1612d, 0x1612f, 0x64, 0x16af0, 0x16af4, 0x64, 0x16b30,
    0x16b36, 0x64, 0x16d63, 0x16d63, 0xa, 0x16d67, 0x16d6a, 0xa,
    0x16f4f, 0x16f4f, 0x64, 0x16f51, 0x16f87, 8, 0x16f8f, 0x16f92,
    0x64, 0x16fe4, 0x16fe4, 0x64, 0x16ff0, 0x16ff1, 0x64, 0x1bc9d,
    0x1bc9e, 0x64, 0x1bca0, 0x1bca3, 3, 0x1cf00, 0x1cf2d, 0x64,
    0x1cf30, 0x1cf46, 0x64, 0x1d165, 0x1d166, 0x64, 0x1d167, 0x1d169,
    0x64, 0x1d16d, 0x1d172, 0x64, 0x1d173, 0x1d17a, 3, 0x1d17b,
    0x1d182, 0x64, 0x1d185, 0x1d18b, 0x64, 0x1d1aa, 0x1d1ad, 0x64,
    0x1d242, 0x1d244, 0x64, 0x1da00, 0x1da36, 0x64, 0x1da3b, 0x1da6c,
    0x64, 0x1da75, 0x1da75, 0x64, 0x1da84, 0x1da84, 0x64, 0x1da9b,
    0x1da9f, 0x64, 0x1daa1, 0x1daaf, 0x64, 0x1e000, 0x1e006, 0x64,
    0x1e008, 0x1e018, 0x64, 0x1e01b, 0x1e021, 0x64, 0x1e023, 0x1e024,
    0x64, 0x1e026, 0x1e02a, 0x64, 0x1e08f, 0x1e08f, 0x64, 0x1e130,
    0x1e136, 0x64, 0x1e2ae, 0x1e2ae, 0x64, 0x1e2ec, 0x1e2ef, 0x64,
    0x1e4ec, 0x1e4ef, 0x64, 0x1e5ee, 0x1e5ef, 0x64, 0x1e6e3, 0x1e6e3,
    0x64, 0x1e6e6, 0x1e6e6, 0x64, 0x1e6ee, 0x1e6ef, 0x64, 0x1e6f5,
    0x1e6f5, 0x64, 0x1e8d0, 0x1e8d6, 0x64, 0x1e944, 0x1e94a, 0x64,
    0x1f004, 0x1f004, 0x10, 0x1f02c, 0x1f02f, 0x10, 0x1f094, 0x1f09f,
    0x10, 0x1f0af, 0x1f0b0, 0x10, 0x1f0c0, 0x1f0c0, 0x10, 0x1f0cf,
    0x1f0cf, 0x10, 0x1f0d0, 0x1f0d0, 0x10, 0x1f0f6, 0x1f0ff, 0x10,
    0x1f170, 0x1f171, 0x10, 0x1f17e, 0x1f17f, 0x10, 0x1f18e, 0x1f18e,
    0x10, 0x1f191, 0x1f19a, 0x10, 0x1f1ae, 0x1f1e5, 0x10, 0x1f1e6,
    0x1f1ff, 6, 0x1f201, 0x1f202, 0x10, 0x1f203, 0x1f20f, 0x10,
    0x1f21a, 0x1f21a, 0x10, 0x1f22f, 0x1f22f, 0x10, 0x1f232, 0x1f23a,
    0x10, 0x1f23c, 0x1f23f, 0x10, 0x1f249, 0x1f24f, 0x10, 0x1f250,
    0x1f251, 0x10, 0x1f252, 0x1f25f, 0x10, 0x1f266, 0x1f2ff, 0x10,
    0x1f300, 0x1f30c, 0x10, 0x1f30d, 0x1f30e, 0x10, 0x1f30f, 0x1f30f,
    0x10, 0x1f310, 0x1f310, 0x10, 0x1f311, 0x1f311, 0x10, 0x1f312,
    0x1f312, 0x10, 0x1f313, 0x1f315, 0x10, 0x1f316, 0x1f318, 0x10,
    0x1f319, 0x1f319, 0x10, 0x1f31a, 0x1f31a, 0x10, 0x1f31b, 0x1f31b,
    0x10, 0x1f31c, 0x1f31c, 0x10, 0x1f31d, 0x1f31e, 0x10, 0x1f31f,
    0x1f320, 0x10, 0x1f321, 0x1f321, 0x10, 0x1f324, 0x1f32c, 0x10,
    0x1f32d, 0x1f32f, 0x10, 0x1f330, 0x1f331, 0x10, 0x1f332, 0x1f333,
    0x10, 0x1f334, 0x1f335, 0x10, 0x1f336, 0x1f336, 0x10, 0x1f337,
    0x1f34a, 0x10, 0x1f34b, 0x1f34b, 0x10, 0x1f34c, 0x1f34f, 0x10,
    0x1f350, 0x1f350, 0x10, 0x1f351, 0x1f37b, 0x10, 0x1f37c, 0x1f37c,
    0x10, 0x1f37d, 0x1f37d, 0x10, 0x1f37e, 0x1f37f, 0x10, 0x1f380,
    0x1f393, 0x10, 0x1f396, 0x1f397, 0x10, 0x1f399, 0x1f39b, 0x10,
    0x1f39e, 0x1f39f, 0x10, 0x1f3a0, 0x1f3c4, 0x10, 0x1f3c5, 0x1f3c5,
    0x10, 0x1f3c6, 0x1f3c6, 0x10, 0x1f3c7, 0x1f3c7, 0x10, 0x1f3c8,
    0x1f3c8, 0x10, 0x1f3c9, 0x1f3c9, 0x10, 0x1f3ca, 0x1f3ca, 0x10,
    0x1f3cb, 0x1f3ce, 0x10, 0x1f3cf, 0x1f3d3, 0x10, 0x1f3d4, 0x1f3df,
    0x10, 0x1f3e0, 0x1f3e3, 0x10, 0x1f3e4, 0x1f3e4, 0x10, 0x1f3e5,
    0x1f3f0, 0x10, 0x1f3f3, 0x1f3f3, 0x10, 0x1f3f4, 0x1f3f4, 0x10,
    0x1f3f5, 0x1f3f5, 0x10, 0x1f3f7, 0x1f3f7, 0x10, 0x1f3f8, 0x1f3fa,
    0x10, 0x1f3fb, 0x1f3ff, 0x64, 0x1f400, 0x1f407, 0x10, 0x1f408,
    0x1f408, 0x10, 0x1f409, 0x1f40b, 0x10, 0x1f40c, 0x1f40e, 0x10,
    0x1f40f, 0x1f410, 0x10, 0x1f411, 0x1f412, 0x10, 0x1f413, 0x1f413,
    0x10, 0x1f414, 0x1f414, 0x10, 0x1f415, 0x1f415, 0x10, 0x1f416,
    0x1f416, 0x10, 0x1f417, 0x1f429, 0x10, 0x1f42a, 0x1f42a, 0x10,
    0x1f42b, 0x1f43e, 0x10, 0x1f43f, 0x1f43f, 0x10, 0x1f440, 0x1f440,
    0x10, 0x1f441, 0x1f441, 0x10, 0x1f442, 0x1f464, 0x10, 0x1f465,
    0x1f465, 0x10, 0x1f466, 0x1f46b, 0x10, 0x1f46c, 0x1f46d, 0x10,
    0x1f46e, 0x1f4ac, 0x10, 0x1f4ad, 0x1f4ad, 0x10, 0x1f4ae, 0x1f4b5,
    0x10, 0x1f4b6, 0x1f4b7, 0x10, 0x1f4b8, 0x1f4eb, 0x10, 0x1f4ec,
    0x1f4ed, 0x10, 0x1f4ee, 0x1f4ee, 0x10, 0x1f4ef, 0x1f4ef, 0x10,
    0x1f4f0, 0x1f4f4, 0x10, 0x1f4f5, 0x1f4f5, 0x10, 0x1f4f6, 0x1f4f7,
    0x10, 0x1f4f8, 0x1f4f8, 0x10, 0x1f4f9, 0x1f4fc, 0x10, 0x1f4fd,
    0x1f4fd, 0x10, 0x1f4ff, 0x1f502, 0x10, 0x1f503, 0x1f503, 0x10,
    0x1f504, 0x1f507, 0x10, 0x1f508, 0x1f508, 0x10, 0x1f509, 0x1f509,
    0x10, 0x1f50a, 0x1f514, 0x10, 0x1f515, 0x1f515, 0x10, 0x1f516,
    0x1f52b, 0x10, 0x1f52c, 0x1f52d, 0x10, 0x1f52e, 0x1f53d, 0x10,
    0x1f549, 0x1f54a, 0x10, 0x1f54b, 0x1f54e, 0x10, 0x1f550, 0x1f55b,
    0x10, 0x1f55c, 0x1f567, 0x10, 0x1f56f, 0x1f570, 0x10, 0x1f573,
    0x1f579, 0x10, 0x1f57a, 0x1f57a, 0x10, 0x1f587, 0x1f587, 0x10,
    0x1f58a, 0x1f58d, 0x10, 0x1f590, 0x1f590, 0x10, 0x1f595, 0x1f596,
    0x10, 0x1f5a4, 0x1f5a4, 0x10, 0x1f5a5, 0x1f5a5, 0x10, 0x1f5a8,
    0x1f5a8, 0x10, 0x1f5b1, 0x1f5b2, 0x10, 0x1f5bc, 0x1f5bc, 0x10,
    0x1f5c2, 0x1f5c4, 0x10, 0x1f5d1, 0x1f5d3, 0x10, 0x1f5dc, 0x1f5de,
    0x10, 0x1f5e1, 0x1f5e1, 0x10, 0x1f5e3, 0x1f5e3, 0x10, 0x1f5e8,
    0x1f5e8, 0x10, 0x1f5ef, 0x1f5ef, 0x10, 0x1f5f3, 0x1f5f3, 0x10,
    0x1f5fa, 0x1f5fa, 0x10, 0x1f5fb, 0x1f5ff, 0x10, 0x1f600, 0x1f600,
    0x10, 0x1f601, 0x1f606, 0x10, 0x1f607, 0x1f608, 0x10, 0x1f609,
    0x1f60d, 0x10, 0x1f60e, 0x1f60e, 0x10, 0x1f60f, 0x1f60f, 0x10,
    0x1f610, 0x1f610, 0x10, 0x1f611, 0x1f611, 0x10, 0x1f612, 0x1f614,
    0x10, 0x1f615, 0x1f615, 0x10, 0x1f616, 0x1f616, 0x10, 0x1f617,
    0x1f617, 0x10, 0x1f618, 0x1f618, 0x10, 0x1f619, 0x1f619, 0x10,
    0x1f61a, 0x1f61a, 0x10, 0x1f61b, 0x1f61b, 0x10, 0x1f61c, 0x1f61e,
    0x10, 0x1f61f, 0x1f61f, 0x10, 0x1f620, 0x1f625, 0x10, 0x1f626,
    0x1f627, 0x10, 0x1f628, 0x1f62b, 0x10, 0x1f62c, 0x1f62c, 0x10,
    0x1f62d, 0x1f62d, 0x10, 0x1f62e, 0x1f62f, 0x10, 0x1f630, 0x1f633,
    0x10, 0x1f634, 0x1f634, 0x10, 0x1f635, 0x1f635, 0x10, 0x1f636,
    0x1f636, 0x10, 0x1f637, 0x1f640, 0x10, 0x1f641, 0x1f644, 0x10,
    0x1f645, 0x1f64f, 0x10, 0x1f680, 0x1f680, 0x10, 0x1f681, 0x1f682,
    0x10, 0x1f683, 0x1f685, 0x10, 0x1f686, 0x1f686, 0x10, 0x1f687,
    0x1f687, 0x10, 0x1f688, 0x1f688, 0x10, 0x1f689, 0x1f689, 0x10,
    0x1f68a, 0x1f68b, 0x10, 0x1f68c, 0x1f68c, 0x10, 0x1f68d, 0x1f68d,
    0x10, 0x1f68e, 0x1f68e, 0x10, 0x1f68f, 0x1f68f, 0x10, 0x1f690,
    0x1f690, 0x10, 0x1f691, 0x1f693, 0x10, 0x1f694, 0x1f694, 0x10,
    0x1f695, 0x1f695, 0x10, 0x1f696, 0x1f696, 0x10, 0x1f697, 0x1f697,
    0x10, 0x1f698, 0x1f698, 0x10, 0x1f699, 0x1f69a, 0x10, 0x1f69b,
    0x1f6a1, 0x10, 0x1f6a2, 0x1f6a2, 0x10, 0x1f6a3, 0x1f6a3, 0x10,
    0x1f6a4, 0x1f6a5, 0x10, 0x1f6a6, 0x1f6a6, 0x10, 0x1f6a7, 0x1f6ad,
    0x10, 0x1f6ae, 0x1f6b1, 0x10, 0x1f6b2, 0x1f6b2, 0x10, 0x1f6b3,
    0x1f6b5, 0x10, 0x1f6b6, 0x1f6b6, 0x10, 0x1f6b7, 0x1f6b8, 0x10,
    0x1f6b9, 0x1f6be, 0x10, 0x1f6bf, 0x1f6bf, 0x10, 0x1f6c0, 0x1f6c0,
    0x10, 0x1f6c1, 0x1f6c5, 0x10, 0x1f6cb, 0x1f6cb, 0x10, 0x1f6cc,
    0x1f6cc, 0x10, 0x1f6cd, 0x1f6cf, 0x10, 0x1f6d0, 0x1f6d0, 0x10,
    0x1f6d1, 0x1f6d2, 0x10, 0x1f6d5, 0x1f6d5, 0x10, 0x1f6d6, 0x1f6d7,
    0x10, 0x1f6d8, 0x1f6d8, 0x10, 0x1f6d9, 0x1f6db, 0x10, 0x1f6dc,
    0x1f6dc, 0x10, 0x1f6dd, 0x1f6df, 0x10, 0x1f6e0, 0x1f6e5, 0x10,
    0x1f6e9, 0x1f6e9, 0x10, 0x1f6eb, 0x1f6ec, 0x10, 0x1f6ed, 0x1f6ef,
    0x10, 0x1f6f0, 0x1f6f0, 0x10, 0x1f6f3, 0x1f6f3, 0x10, 0x1f6f4,
    0x1f6f6, 0x10, 0x1f6f7, 0x1f6f8, 0x10, 0x1f6f9, 0x1f6f9, 0x10,
    0x1f6fa, 0x1f6fa, 0x10, 0x1f6fb, 0x1f6fc, 0x10, 0x1f6fd, 0x1f6ff,
    0x10, 0x1f7da, 0x1f7df, 0x10, 0x1f7e0, 0x1f7eb, 0x10, 0x1f7ec,
    0x1f7ef, 0x10, 0x1f7f0, 0x1f7f0, 0x10, 0x1f7f1, 0x1f7ff, 0x10,
    0x1f80c, 0x1f80f, 0x10, 0x1f848, 0x1f84f, 0x10, 0x1f85a, 0x1f85f,
    0x10, 0x1f888, 0x1f88f, 0x10, 0x1f8ae, 0x1f8af, 0x10, 0x1f8bc,
    0x1f8bf, 0x10, 0x1f8c2, 0x1f8cf, 0x10, 0x1f8d9, 0x1f8ff, 0x10,
    0x1f90c, 0x1f90c, 0x10, 0x1f90d, 0x1f90f, 0x10, 0x1f910, 0x1f918,
    0x10, 0x1f919, 0x1f91e, 0x10, 0x1f91f, 0x1f91f, 0x10, 0x1f920,
    0x1f927, 0x10, 0x1f928, 0x1f92f, 0x10, 0x1f930, 0x1f930, 0x10,
    0x1f931, 0x1f932, 0x10, 0x1f933, 0x1f93a, 0x10, 0x1f93c, 0x1f93e,
    0x10, 0x1f93f, 0x1f93f, 0x10, 0x1f940, 0x1f945, 0x10, 0x1f947,
    0x1f94b, 0x10, 0x1f94c, 0x1f94c, 0x10, 0x1f94d, 0x1f94f, 0x10,
    0x1f950, 0x1f95e, 0x10, 0x1f95f, 0x1f96b, 0x10, 0x1f96c, 0x1f970,
    0x10, 0x1f971, 0x1f971, 0x10, 0x1f972, 0x1f972, 0x10, 0x1f973,
    0x1f976, 0x10, 0x1f977, 0x1f978, 0x10, 0x1f979, 0x1f979, 0x10,
    0x1f97a, 0x1f97a, 0x10, 0x1f97b, 0x1f97b, 0x10, 0x1f97c, 0x1f97f,
    0x10, 0x1f980, 0x1f984, 0x10, 0x1f985, 0x1f991, 0x10, 0x1f992,
    0x1f997, 0x10, 0x1f998, 0x1f9a2, 0x10, 0x1f9a3, 0x1f9a4, 0x10,
    0x1f9a5, 0x1f9aa, 0x10, 0x1f9ab, 0x1f9ad, 0x10, 0x1f9ae, 0x1f9af,
    0x10, 0x1f9b0, 0x1f9b9, 0x10, 0x1f9ba, 0x1f9bf, 0x10, 0x1f9c0,
    0x1f9c0, 0x10, 0x1f9c1, 0x1f9c2, 0x10, 0x1f9c3, 0x1f9ca, 0x10,
    0x1f9cb, 0x1f9cb, 0x10, 0x1f9cc, 0x1f9cc, 0x10, 0x1f9cd, 0x1f9cf,
    0x10, 0x1f9d0, 0x1f9e6, 0x10, 0x1f9e7, 0x1f9ff, 0x10, 0x1fa58,
    0x1fa5f, 0x10, 0x1fa6e, 0x1fa6f, 0x10, 0x1fa70, 0x1fa73, 0x10,
    0x1fa74, 0x1fa74, 0x10, 0x1fa75, 0x1fa77, 0x10, 0x1fa78, 0x1fa7a,
    0x10, 0x1fa7b, 0x1fa7c, 0x10, 0x1fa7d, 0x1fa7f, 0x10, 0x1fa80,
    0x1fa82, 0x10, 0x1fa83, 0x1fa86, 0x10, 0x1fa87, 0x1fa88, 0x10,
    0x1fa89, 0x1fa89, 0x10, 0x1fa8a, 0x1fa8a, 0x10, 0x1fa8b, 0x1fa8d,
    0x10, 0x1fa8e, 0x1fa8e, 0x10, 0x1fa8f, 0x1fa8f, 0x10, 0x1fa90,
    0x1fa95, 0x10, 0x1fa96, 0x1faa8, 0x10, 0x1faa9, 0x1faac, 0x10,
    0x1faad, 0x1faaf, 0x10, 0x1fab0, 0x1fab6, 0x10, 0x1fab7, 0x1faba,
    0x10, 0x1fabb, 0x1fabd, 0x10, 0x1fabe, 0x1fabe, 0x10, 0x1fabf,
    0x1fabf, 0x10, 0x1fac0, 0x1fac2, 0x10, 0x1fac3, 0x1fac5, 0x10,
    0x1fac6, 0x1fac6, 0x10, 0x1fac7, 0x1fac7, 0x10, 0x1fac8, 0x1fac8,
    0x10, 0x1fac9, 0x1facc, 0x10, 0x1facd, 0x1facd, 0x10, 0x1face,
    0x1facf, 0x10, 0x1fad0, 0x1fad6, 0x10, 0x1fad7, 0x1fad9, 0x10,
    0x1fada, 0x1fadb, 0x10, 0x1fadc, 0x1fadc, 0x10, 0x1fadd, 0x1fade,
    0x10, 0x1fadf, 0x1fadf, 0x10, 0x1fae0, 0x1fae7, 0x10, 0x1fae8,
    0x1fae8, 0x10, 0x1fae9, 0x1fae9, 0x10, 0x1faea, 0x1faea, 0x10,
    0x1faeb, 0x1faee, 0x10, 0x1faef, 0x1faef, 0x10, 0x1faf0, 0x1faf6,
    0x10, 0x1faf7, 0x1faf8, 0x10, 0x1faf9, 0x1faff, 0x10, 0x1fc00,
    0x1fffd, 0x10, 0xe0000, 0xe0000, 3, 0xe0001, 0xe0001, 3,
    0xe0002, 0xe001f, 3, 0xe0020, 0xe007f, 0x64, 0xe0080, 0xe00ff,
    3, 0xe0100, 0xe01ef, 0x64, 0xe01f0, 0xe0fff, 3
]));
';

    public static final GRAPHEMES_ABI_SOURCE = '
// Business ABI adapter over the resident Graphemes class: the boundary
// vector crosses whole from the resident i32 domain into the business
// u32 domain, element by element. Every scalar operation keeps its
// call-site cast and does not pass through here.
pub fn boundaries(s: &UStr) -> Vec<u32> {
    let mut out = Vec::new();
    for unit in Graphemes::graphemes_boundaries(s) {
        out.push(u32::try_from(unit).unwrap_or(0));
    }
    out
}
';

    /**
        Zero-unsafe, Send + Sync immutable shared slice backing std.ReadOnlyArray<T>.
        Empty values allocate nothing (None); clones are O(1) atomic refcount bumps.
    **/
    public static final SHARED_SLICE_SOURCE = '
use std::cmp::Ordering;
use std::fmt;
use std::hash::{Hash, Hasher};
use std::ops::Deref;
use std::sync::Arc;

pub struct SharedSlice<T>(Option<Arc<Vec<T>>>);

const _: () = assert!(std::mem::size_of::<SharedSlice<i32>>() == 8);

impl<T> Clone for SharedSlice<T> {
    #[inline]
    fn clone(&self) -> Self {
        match &self.0 {
            None => Self(None),
            Some(arc) => Self(Some(Arc::clone(arc))),
        }
    }
}

impl<T> Default for SharedSlice<T> {
    #[inline]
    fn default() -> Self {
        Self(None)
    }
}

impl<T: std::fmt::Display> std::fmt::Display for SharedSlice<T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        f.write_str("[")?;
        if let Some(arc) = &self.0 {
            for (i, item) in arc.iter().enumerate() {
                if i > 0 { f.write_str(", ")?; }
                write!(f, "{}", item)?;
            }
        }
        f.write_str("]")
    }
}

impl<T> SharedSlice<T> {
    #[inline]
    pub const fn new() -> Self {
        Self(None)
    }

    #[inline]
    pub fn from_vec(v: Vec<T>) -> Self {
        if v.is_empty() {
            Self(None)
        } else {
            Self(Some(Arc::new(v)))
        }
    }

    #[inline]
    pub fn from_slice(s: &[T]) -> Self
    where
        T: Clone,
    {
        if s.is_empty() {
            Self(None)
        } else {
            Self(Some(Arc::new(s.to_vec())))
        }
    }

    #[inline]
    pub fn as_slice(&self) -> &[T] {
        match &self.0 {
            None => &[],
            Some(arc) => arc.as_slice(),
        }
    }

    #[inline]
    pub fn to_vec(&self) -> Vec<T>
    where
        T: Clone,
    {
        self.as_slice().to_vec()
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.as_slice().len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.as_slice().is_empty()
    }

    #[inline]
    pub fn ptr_eq(&self, other: &Self) -> bool {
        match (&self.0, &other.0) {
            (None, None) => true,
            (Some(a), Some(b)) => Arc::ptr_eq(a, b),
            _ => false,
        }
    }
}

impl<T> Deref for SharedSlice<T> {
    type Target = [T];

    #[inline]
    fn deref(&self) -> &[T] {
        self.as_slice()
    }
}

impl<T> AsRef<[T]> for SharedSlice<T> {
    #[inline]
    fn as_ref(&self) -> &[T] {
        self.as_slice()
    }
}

impl<T: fmt::Debug> fmt::Debug for SharedSlice<T> {
    fn fmt(&self, f: &mut fmt::Formatter<\'_>) -> fmt::Result {
        fmt::Debug::fmt(self.as_slice(), f)
    }
}

impl<T: PartialEq> PartialEq for SharedSlice<T> {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl<T: Eq> Eq for SharedSlice<T> {}

impl<T: PartialOrd> PartialOrd for SharedSlice<T> {
    #[inline]
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        self.as_slice().partial_cmp(other.as_slice())
    }
}

impl<T: Ord> Ord for SharedSlice<T> {
    #[inline]
    fn cmp(&self, other: &Self) -> Ordering {
        self.as_slice().cmp(other.as_slice())
    }
}

impl<T: Hash> Hash for SharedSlice<T> {
    #[inline]
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.as_slice().hash(state);
    }
}

impl<T: PartialEq> PartialEq<Vec<T>> for SharedSlice<T> {
    #[inline]
    fn eq(&self, other: &Vec<T>) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl<T: PartialEq> PartialEq<SharedSlice<T>> for Vec<T> {
    #[inline]
    fn eq(&self, other: &SharedSlice<T>) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl<T: PartialEq> PartialEq<[T]> for SharedSlice<T> {
    #[inline]
    fn eq(&self, other: &[T]) -> bool {
        self.as_slice() == other
    }
}

impl<T: PartialEq> PartialEq<&[T]> for SharedSlice<T> {
    #[inline]
    fn eq(&self, other: &&[T]) -> bool {
        self.as_slice() == *other
    }
}

impl<T> From<Vec<T>> for SharedSlice<T> {
    #[inline]
    fn from(v: Vec<T>) -> Self {
        Self::from_vec(v)
    }
}

impl<T: Clone> From<&[T]> for SharedSlice<T> {
    #[inline]
    fn from(s: &[T]) -> Self {
        Self::from_slice(s)
    }
}

impl<\'a, T> IntoIterator for &\'a SharedSlice<T> {
    type Item = &\'a T;
    type IntoIter = std::slice::Iter<\'a, T>;

    #[inline]
    fn into_iter(self) -> Self::IntoIter {
        self.as_slice().iter()
    }
}

impl<T: Clone> IntoIterator for SharedSlice<T> {
    type Item = T;
    type IntoIter = std::vec::IntoIter<T>;

    #[inline]
    fn into_iter(self) -> Self::IntoIter {
        self.to_vec().into_iter()
    }
}

#[cfg(test)]
mod tests {
    use super::SharedSlice;

    fn assert_send_sync<T: Send + Sync>() {}

    #[test]
    fn shared_slice_is_send_sync() {
        assert_send_sync::<SharedSlice<i32>>();
        assert_send_sync::<SharedSlice<String>>();
    }

    #[test]
    fn empty_is_zero_alloc_and_equal() {
        let a: SharedSlice<i32> = SharedSlice::new();
        let b: SharedSlice<i32> = SharedSlice::default();
        let c: SharedSlice<i32> = SharedSlice::from_vec(Vec::new());
        let d: SharedSlice<i32> = SharedSlice::from_slice(&[]);
        assert!(a.is_empty());
        assert_eq!(a.len(), 0);
        assert_eq!(a, b);
        assert_eq!(a, c);
        assert_eq!(a, d);
        assert!(a.ptr_eq(&b));
        assert!(a.ptr_eq(&c));
        assert!(a.ptr_eq(&d));
    }

    #[test]
    fn clone_shares_buffer_o1() {
        let a = SharedSlice::from_vec(vec![10, 20, 30]);
        let b = a.clone();
        assert!(a.ptr_eq(&b));
        assert_eq!(a.len(), 3);
        assert_eq!(a[0], 10);
        assert_eq!(b[2], 30);
        assert_eq!(a, b);
        assert_eq!(a, vec![10, 20, 30]);
        assert_eq!(a, &[10, 20, 30][..]);
        let mut sum = 0;
        for item in &b {
            sum += *item;
        }
        assert_eq!(sum, 60);
    }

    #[test]
    fn from_slice_and_to_vec_roundtrip() {
        let src = [1i32, 2, 3, 4];
        let shared = SharedSlice::from_slice(&src);
        let owned = shared.to_vec();
        assert_eq!(owned, vec![1, 2, 3, 4]);
    }
}
';

    public static final EREG_SOURCE = '
use crate::runtime::u_string::{UStr, UString};

#[derive(Debug, Clone, PartialEq)]
pub struct EReg {
    pattern: String,
    global: bool,
    ignore_case: bool,
}

impl EReg {
    pub fn new(pattern: &UStr, opt: &UStr) -> Self {
        let opt_s = opt.to_utf8_lossy();
        Self {
            pattern: pattern.to_utf8_lossy(),
            global: opt_s.contains("g"),
            ignore_case: opt_s.contains("i"),
        }
    }

    pub fn is_match(&self, s: &UStr) -> bool {
        let text = s.to_utf8_lossy();
        let pat = self.pattern.as_str();
        let anchored_start = pat.starts_with(\'^\');
        let anchored_end = pat.ends_with(\'$\') && !pat.ends_with("\\\\$");
        let core = &pat[usize::from(anchored_start)..pat.len() - usize::from(anchored_end)];
        let chars: Vec<char> = text.chars().collect();
        let pchars: Vec<char> = core.chars().collect();
        if anchored_start {
            self.match_here(&pchars, 0, &chars, 0, anchored_end).is_some()
        } else {
            (0..=chars.len()).any(|i| self.match_here(&pchars, 0, &chars, i, anchored_end).is_some())
        }
    }

    pub fn replace(&self, s: &UStr, by: &UStr) -> UString {
        let text = s.to_utf8_lossy();
        let repl = by.to_utf8_lossy();
        let pat = self.pattern.as_str();
        let anchored_start = pat.starts_with(\'^\');
        let anchored_end = pat.ends_with(\'$\') && !pat.ends_with("\\\\$");
        let core = &pat[usize::from(anchored_start)..pat.len() - usize::from(anchored_end)];
        let chars: Vec<char> = text.chars().collect();
        let pchars: Vec<char> = core.chars().collect();
        let mut out = String::new();
        let mut i = 0;
        let mut replaced = false;
        while i <= chars.len() {
            if (!replaced || self.global) && (!anchored_start || i == 0) {
                if let Some(end) = self.match_here(&pchars, 0, &chars, i, anchored_end) {
                    out.push_str(&repl);
                    replaced = true;
                    if end > i {
                        i = end;
                        continue;
                    }
                    if i < chars.len() {
                        out.push(chars[i]);
                    }
                    i += 1;
                    continue;
                }
            }
            if i < chars.len() {
                out.push(chars[i]);
            }
            i += 1;
        }
        UString::from(out.as_str())
    }

    fn match_here(&self, pat: &[char], pi: usize, text: &[char], ti: usize, anchored_end: bool) -> Option<usize> {
        if pi >= pat.len() {
            return if !anchored_end || ti == text.len() { Some(ti) } else { None };
        }
        if pat[pi] == \'(\' {
            if let Some((close, alts)) = Self::parse_group(pat, pi) {
                let (quant, next_pi) = Self::parse_quant(pat, close + 1);
                return self.match_group(&alts, quant, pat, next_pi, text, ti, anchored_end);
            }
        }
        let (atom_end, atom) = Self::parse_atom(pat, pi);
        let (quant, next_pi) = Self::parse_quant(pat, atom_end);
        match quant {
            \'*\' => {
                let mut cur = ti;
                let mut stops = vec![ti];
                while cur < text.len() && self.atom_matches(&atom, text[cur]) {
                    cur += 1;
                    stops.push(cur);
                }
                for s in stops.into_iter().rev() {
                    if let Some(end) = self.match_here(pat, next_pi, text, s, anchored_end) {
                        return Some(end);
                    }
                }
                None
            }
            \'+\' => {
                let mut cur = ti;
                let mut stops = Vec::new();
                while cur < text.len() && self.atom_matches(&atom, text[cur]) {
                    cur += 1;
                    stops.push(cur);
                }
                for s in stops.into_iter().rev() {
                    if let Some(end) = self.match_here(pat, next_pi, text, s, anchored_end) {
                        return Some(end);
                    }
                }
                None
            }
            \'?\' => {
                if ti < text.len() && self.atom_matches(&atom, text[ti]) {
                    if let Some(end) = self.match_here(pat, next_pi, text, ti + 1, anchored_end) {
                        return Some(end);
                    }
                }
                self.match_here(pat, next_pi, text, ti, anchored_end)
            }
            _ => {
                if ti < text.len() && self.atom_matches(&atom, text[ti]) {
                    self.match_here(pat, next_pi, text, ti + 1, anchored_end)
                } else {
                    None
                }
            }
        }
    }

    fn match_group(&self, alts: &[Vec<char>], quant: char, pat: &[char], next_pi: usize, text: &[char], ti: usize, anchored_end: bool) -> Option<usize> {
        if quant == \'?\' {
            for alt in alts {
                if let Some(mid) = self.match_here(alt, 0, text, ti, false) {
                    if let Some(end) = self.match_here(pat, next_pi, text, mid, anchored_end) {
                        return Some(end);
                    }
                }
            }
            return self.match_here(pat, next_pi, text, ti, anchored_end);
        }
        for alt in alts {
            if let Some(mid) = self.match_here(alt, 0, text, ti, false) {
                if let Some(end) = self.match_here(pat, next_pi, text, mid, anchored_end) {
                    return Some(end);
                }
            }
        }
        None
    }

    fn parse_group(pat: &[char], start: usize) -> Option<(usize, Vec<Vec<char>>)> {
        let mut depth = 0usize;
        let mut alts = Vec::new();
        let mut cur = Vec::new();
        let mut i = start;
        let mut in_class = false;
        while i < pat.len() {
            let c = pat[i];
            if c == \'\\\\\' && i + 1 < pat.len() {
                if depth > 0 {
                    cur.push(c);
                    cur.push(pat[i + 1]);
                }
                i += 2;
                continue;
            }
            if c == \'[\' {
                in_class = true;
            } else if c == \']\' {
                in_class = false;
            }
            if !in_class {
                if c == \'(\' {
                    if depth > 0 {
                        cur.push(c);
                    }
                    depth += 1;
                    i += 1;
                    continue;
                }
                if c == \')\' {
                    depth = depth.saturating_sub(1);
                    if depth == 0 {
                        alts.push(cur);
                        return Some((i, alts));
                    }
                    cur.push(c);
                    i += 1;
                    continue;
                }
                if c == \'|\' && depth == 1 {
                    alts.push(cur);
                    cur = Vec::new();
                    i += 1;
                    continue;
                }
            }
            if depth > 0 {
                cur.push(c);
            }
            i += 1;
        }
        None
    }

    fn parse_quant(pat: &[char], pi: usize) -> (char, usize) {
        if pi < pat.len() && (pat[pi] == \'*\' || pat[pi] == \'+\' || pat[pi] == \'?\') {
            (pat[pi], pi + 1)
        } else {
            (\' \', pi)
        }
    }

    fn parse_atom(pat: &[char], pi: usize) -> (usize, (bool, bool, Vec<(char, char)>)) {
        if pat[pi] == \'\\\\\' && pi + 1 < pat.len() {
            return (pi + 2, (false, false, vec![(pat[pi + 1], pat[pi + 1])]));
        }
        if pat[pi] == \'.\' {
            return (pi + 1, (true, false, Vec::new()));
        }
        if pat[pi] == \'[\' {
            let mut i = pi + 1;
            let mut negated = false;
            if i < pat.len() && pat[i] == \'^\' {
                negated = true;
                i += 1;
            }
            let mut ranges = Vec::new();
            while i < pat.len() && pat[i] != \']\' {
                let start_c = if pat[i] == \'\\\\\' && i + 1 < pat.len() {
                    i += 1;
                    pat[i]
                } else {
                    pat[i]
                };
                if i + 2 < pat.len() && pat[i + 1] == \'-\' && pat[i + 2] != \']\' {
                    let end_c = pat[i + 2];
                    ranges.push((start_c, end_c));
                    i += 3;
                } else {
                    ranges.push((start_c, start_c));
                    i += 1;
                }
            }
            if i < pat.len() {
                i += 1;
            }
            return (i, (false, negated, ranges));
        }
        (pi + 1, (false, false, vec![(pat[pi], pat[pi])]))
    }

    fn atom_matches(&self, atom: &(bool, bool, Vec<(char, char)>), ch: char) -> bool {
        if atom.0 {
            return ch != \'\\n\';
        }
        let c = if self.ignore_case { ch.to_ascii_lowercase() } else { ch };
        let mut hit = false;
        for &(lo, hi) in &atom.2 {
            let l = if self.ignore_case { lo.to_ascii_lowercase() } else { lo };
            let h = if self.ignore_case { hi.to_ascii_lowercase() } else { hi };
            if c >= l && c <= h {
                hit = true;
                break;
            }
        }
        if atom.1 { !hit } else { hit }
    }
}
';
}
