//! Ruby objects to V8's structured clone format and back.
//! https://chromium.googlesource.com/v8/v8/+/refs/heads/main/src/objects/value-serializer.cc

use std::borrow::Cow;
use std::cell::RefCell;
use std::collections::HashMap;

use magnus::rb_sys::AsRawValue;
use magnus::typed_data::Obj;
use magnus::value::{Opaque, ReprValue};
use magnus::{
    DataTypeFunctions, Error, Float, Integer, IntoValue, Object, RArray, RHash, RString, Ruby, Symbol, Time,
    TypedData, Value, encoding::EncodingCapable, gc, r_hash::ForEach,
};

use crate::classes::Classes;
use crate::context;
use crate::engine::message::{Data, Text};
use crate::rb;

const MAX_DEPTH: usize = 512;
const MAX_BIGINT_BYTES: usize = 16 << 20;
const HEADER: [u8; 2] = [0xFF, 16];

/// Keeps objects alive, and at the same address, while only Rust knows about them.
#[derive(TypedData, Default)]
#[magnus(class = "MiniRacer::Pins", mark, free_immediately)]
pub struct Pins(RefCell<Vec<Opaque<Value>>>);

impl DataTypeFunctions for Pins {
    fn mark(&self, marker: &gc::Marker) {
        if let Ok(pins) = self.0.try_borrow() {
            pins.iter().for_each(|value| marker.mark(*value));
        }
    }
}

impl Pins {
    fn push(&self, value: Value) -> usize {
        let mut pins = self.0.borrow_mut();
        // Growing the vector cannot run the GC, so `mark` never finds it borrowed.
        pins.push(value.into());
        pins.len() - 1
    }

    fn get(&self, index: usize) -> Option<Opaque<Value>> {
        self.0.borrow().get(index).copied()
    }

    fn truncate(&self, length: usize) {
        self.0.borrow_mut().truncate(length);
    }
}

pub fn text(classes: &Classes, string: RString) -> Text {
    let encoding = string.enc_get();
    if encoding == classes.latin1 {
        Text::Latin1(rb::bytes(string))
    } else if encoding == classes.utf16le {
        let units =
            |bytes: &[u8]| bytes.as_chunks::<2>().0.iter().map(|unit| u16::from_le_bytes(*unit)).collect();
        Text::Utf16(rb::with_bytes(string, units))
    } else {
        Text::Utf8(rb::bytes(string))
    }
}

// Ruby to JavaScript.

pub fn dump(ruby: &Ruby, classes: &Classes, value: Value) -> Result<Vec<u8>, DumpError> {
    let (pins, entries) = (ruby.obj_wrap(Pins::default()), ruby.obj_wrap(Pins::default()));
    let mut writer =
        Writer { ruby, classes, pins, entries, out: Vec::with_capacity(64), ids: HashMap::new(), next_id: 0 };
    writer.out.extend_from_slice(&HEADER);
    let result = writer.value(value, 0);
    let out = std::mem::take(&mut writer.out);
    rb::keep_alive((pins, entries, value));
    result.map(|()| out)
}

pub enum DumpError {
    /// The value cannot be sent to JavaScript.
    Unsupported(Cow<'static, str>),
    Raised(Error),
}

impl From<Error> for DumpError {
    fn from(error: Error) -> Self {
        DumpError::Raised(error)
    }
}

struct Writer<'r> {
    ruby: &'r Ruby,
    classes: &'r Classes,
    pins: Obj<Pins>,
    /// The keys and values of the hashes that are being written.
    entries: Obj<Pins>,
    out: Vec<u8>,
    ids: HashMap<rb_sys::VALUE, u64>,
    next_id: u64,
}

impl Writer<'_> {
    fn varint(&mut self, mut value: u64) {
        while value > 127 {
            self.out.push(value as u8 | 0x80);
            value >>= 7;
        }
        self.out.push(value as u8);
    }

    fn int(&mut self, value: i32) {
        self.out.push(b'I');
        self.varint(((value << 1) ^ (value >> 31)) as u32 as u64);
    }

    fn number(&mut self, value: f64) {
        self.out.push(b'N');
        self.out.extend_from_slice(&value.to_le_bytes());
    }

    fn date(&mut self, milliseconds: f64) {
        self.next_id += 1;
        self.out.push(b'D');
        self.out.extend_from_slice(&milliseconds.to_le_bytes());
    }

    fn bytes(&mut self, tag: u8, bytes: &[u8]) {
        self.out.push(tag);
        self.varint(bytes.len() as u64);
        self.out.extend_from_slice(bytes);
    }

    fn string(&mut self, string: RString) {
        let encoding = string.enc_get();
        let tag = if encoding == self.classes.latin1 {
            b'"'
        } else if encoding == self.classes.utf16le {
            b'c'
        } else {
            b'S'
        };
        rb::with_bytes(string, |bytes| {
            let length = if tag == b'c' { bytes.len() & !1 } else { bytes.len() };
            self.bytes(tag, &bytes[..length]);
        });
    }

    fn integer(&mut self, integer: Integer) -> Result<(), DumpError> {
        // Larger numbers than these can lose precision.
        const EXACT: i64 = (1 << 53) - 1;
        if let Ok(value) = integer.to_i64() {
            if let Ok(value) = i32::try_from(value) {
                self.int(value);
                return Ok(());
            }
            if (-EXACT..=EXACT).contains(&value) {
                self.number(value as f64);
                return Ok(());
            }
        }
        let (negative, words) = rb::unpack_integer(integer, MAX_BIGINT_BYTES / 8)
            .ok_or(DumpError::Unsupported("bigint too big".into()))?;
        self.out.push(b'Z');
        self.varint((words.len() * 8) as u64 * 2 + negative as u64);
        words.iter().for_each(|word| self.out.extend_from_slice(&word.to_le_bytes()));
        Ok(())
    }

    /// Writes a reference and returns true if `value` was written before.
    fn seen(&mut self, value: Value) -> bool {
        if let Some(id) = self.ids.get(&value.as_raw()).copied() {
            self.out.push(b'^');
            self.varint(id);
            return true;
        }
        self.pins.push(value);
        self.ids.insert(value.as_raw(), self.next_id);
        self.next_id += 1;
        false
    }

    fn value(&mut self, value: Value, depth: usize) -> Result<(), DumpError> {
        if depth > MAX_DEPTH {
            return Err(DumpError::Unsupported("max depth exceeded".into()));
        }
        if let Some(string) = RString::from_value(value) {
            self.string(string);
        } else if value.is_nil() {
            self.out.push(b'0');
        } else if let Some(integer) = Integer::from_value(value) {
            self.integer(integer)?;
        } else if let Some(hash) = RHash::from_value(value) {
            self.hash(hash, depth)?;
        } else if let Some(array) = RArray::from_value(value) {
            self.array(array, depth)?;
        } else if let Some(symbol) = Symbol::from_value(value) {
            let name: RString = symbol.funcall("name", ())?;
            self.string(name);
        } else if value.is_kind_of(self.ruby.class_true_class()) {
            self.out.push(b'T');
        } else if value.is_kind_of(self.ruby.class_false_class()) {
            self.out.push(b'F');
        } else if let Some(float) = Float::from_value(value) {
            self.number(float.to_f64());
        } else {
            self.object(value)?;
        }
        Ok(())
    }

    fn array(&mut self, array: RArray, depth: usize) -> Result<(), DumpError> {
        if self.seen(array.as_value()) {
            return Ok(());
        }
        let length = array.len();
        self.out.push(b'A');
        self.varint(length as u64);
        for index in 0..length {
            // Converting an earlier element can run Ruby code that shortens the array.
            self.value(array.entry(index as isize)?, depth + 1)?;
        }
        self.out.extend_from_slice(b"$\0");
        self.varint(length as u64);
        Ok(())
    }

    fn hash(&mut self, hash: RHash, depth: usize) -> Result<(), DumpError> {
        if self.seen(hash.as_value()) {
            return Ok(());
        }
        self.out.push(b'o');
        // Converting inside `foreach` would need far more stack for each level.
        let start = self.entries.0.borrow().len();
        hash.foreach(|key: Value, value: Value| {
            self.entries.push(key);
            self.entries.push(value);
            Ok(ForEach::Continue)
        })?;
        let mut count = 0;
        while let (Some(key), Some(value)) =
            (self.entries.get(start + count * 2), self.entries.get(start + count * 2 + 1))
        {
            let key = self.ruby.get_inner(key);
            let valid = RString::from_value(key).is_some()
                || Symbol::from_value(key).is_some()
                || Integer::from_value(key).is_some();
            if !valid {
                let message = "hash keys must be strings, symbols or integers";
                return Err(DumpError::Unsupported(message.into()));
            }
            self.value(key, depth + 1)?;
            self.value(self.ruby.get_inner(value), depth + 1)?;
            count += 1;
        }
        self.entries.truncate(start);
        self.out.push(b'{');
        self.varint(count as u64);
        Ok(())
    }

    fn object(&mut self, value: Value) -> Result<(), DumpError> {
        let mut time =
            Time::from_value(value).filter(|_| value.class().as_raw() == self.ruby.class_time().as_raw());
        if rb::is_c_data(value) {
            if time.is_none() && self.classes.is_date(self.ruby, value) {
                time = Time::from_value(value.funcall("to_time", ())?);
            }
            if time.is_none() {
                self.bytes(b'S', b"Undefined Conversion");
                return Ok(());
            }
        } else if value.is_kind_of(self.ruby.get_inner(self.classes.binary)) {
            let data = context::check_string(self.ruby, value.funcall("data", ())?)?;
            let bytes = rb::bytes(data);
            self.next_id += 2;
            self.bytes(b'B', &bytes);
            self.out.extend_from_slice(b"VB\0");
            self.varint(bytes.len() as u64);
            self.out.push(0);
            return Ok(());
        } else if value.respond_to("to_time", false)? {
            // ActiveSupport::TimeWithZone, for example.
            time = Time::from_value(value.funcall("to_time", ())?);
        }
        let Some(time) = time else {
            let class = rb::class_name(value);
            return Err(DumpError::Unsupported(format!("unsupported type {class}").into()));
        };
        let time = time.timespec()?;
        self.date(time.tv_sec as f64 * 1e3 + (time.tv_nsec / 1000) as f64 / 1e3);
        Ok(())
    }
}

// JavaScript to Ruby.

pub fn load(ruby: &Ruby, classes: &Classes, data: &Data) -> Result<Value, Error> {
    // Most replies are small, and these need no bookkeeping.
    match *data.bytes {
        [_, _, b'_' | b'0'] => return Ok(ruby.qnil().as_value()),
        [_, _, b'T'] => return Ok(ruby.qtrue().as_value()),
        [_, _, b'F'] => return Ok(ruby.qfalse().as_value()),
        [_, _, b'I', byte] if byte < 0x80 => {
            let value = (byte >> 1) as i64 ^ -((byte & 1) as i64);
            return Ok(ruby.into_value(value));
        }
        _ => {}
    }
    let pins = ruby.obj_wrap(Pins::default());
    let mut reader =
        Reader { ruby, classes, pins, input: &data.bytes, functions: data.functions, keys: HashMap::new() };
    let result = reader.document();
    rb::keep_alive(pins);
    result.map_err(|error| match error {
        LoadError::Malformed(message) => Error::new(ruby.get_inner(classes.runtime_error), message),
        LoadError::Raised(error) => error,
    })
}

pub fn load_arguments(ruby: &Ruby, classes: &Classes, data: &Data) -> Result<RArray, Error> {
    RArray::from_value(load(ruby, classes, data)?)
        .ok_or_else(|| Error::new(ruby.get_inner(classes.runtime_error), "bad callback arguments"))
}

enum LoadError {
    Malformed(&'static str),
    Raised(Error),
}

impl From<Error> for LoadError {
    fn from(error: Error) -> Self {
        LoadError::Raised(error)
    }
}

type Load<T> = Result<T, LoadError>;

/// V8 numbers objects as it writes them: the wrapper, the marker, and then the value.
const MARKER: u64 = 1;

const TOO_SHORT: LoadError = LoadError::Malformed("input too short");

struct Reader<'r, 'b> {
    ruby: &'r Ruby,
    classes: &'r Classes,
    /// Every object so far, in the order in which V8 numbered them.
    pins: Obj<Pins>,
    input: &'b [u8],
    /// The input is `[marker, value]`, see `Data`.
    functions: bool,
    keys: HashMap<&'b [u8], Opaque<Value>>,
}

impl<'b> Reader<'_, 'b> {
    fn peek(&self) -> Load<u8> {
        self.input.first().copied().ok_or(TOO_SHORT)
    }

    fn byte(&mut self) -> Load<u8> {
        let byte = self.peek()?;
        self.input = &self.input[1..];
        Ok(byte)
    }

    fn accept(&mut self, byte: u8) -> Load<bool> {
        let found = self.peek()? == byte;
        if found {
            self.byte()?;
        }
        Ok(found)
    }

    fn take(&mut self, length: u64) -> Load<&'b [u8]> {
        let length = usize::try_from(length).map_err(|_| TOO_SHORT)?;
        let (taken, rest) = self.input.split_at_checked(length).ok_or(TOO_SHORT)?;
        self.input = rest;
        Ok(taken)
    }

    fn varint(&mut self) -> Load<u64> {
        let mut value = 0u64;
        for shift in (0..64).step_by(7) {
            let byte = self.byte()?;
            let bits = (byte & 0x7F) as u64;
            if shift == 63 && bits > 1 {
                break;
            }
            value |= bits << shift;
            if byte < 0x80 {
                return Ok(value);
            }
        }
        Err(LoadError::Malformed("bad varint"))
    }

    fn zigzag(&mut self) -> Load<i64> {
        let value = self.varint()?;
        Ok((value >> 1) as i64 ^ -((value & 1) as i64))
    }

    fn double(&mut self) -> Load<f64> {
        let bytes = self.take(8)?;
        Ok(f64::from_le_bytes(bytes.try_into().map_err(|_| TOO_SHORT)?))
    }

    fn sized(&mut self) -> Load<&'b [u8]> {
        let length = self.varint()?;
        self.take(length)
    }

    fn document(&mut self) -> Load<Value> {
        if self.take(2)? != HEADER {
            return Err(LoadError::Malformed("bad header"));
        }
        let value = self.value(0)?;
        if !self.functions {
            return Ok(value);
        }
        let wrapper = RArray::from_value(value).ok_or(LoadError::Malformed("bad functions"))?;
        Ok(wrapper.entry(1)?)
    }

    fn value(&mut self, depth: usize) -> Load<Value> {
        if depth > MAX_DEPTH {
            return Err(LoadError::Malformed("too much recursion"));
        }
        let tag = self.byte()?;
        Ok(match tag {
            // Padding, which aligns two-byte strings.
            0 => return self.value(depth + 1),
            b'_' | b'0' => self.ruby.qnil().as_value(),
            b'T' => self.ruby.qtrue().as_value(),
            b'F' => self.ruby.qfalse().as_value(),
            b'I' => self.zigzag()?.into_value_with(self.ruby),
            b'N' => {
                let value = self.double()?;
                self.number(value)?
            }
            b'Z' => self.bigint()?,
            b'"' | b'S' | b'c' => self.string(tag)?,
            b'o' => self.object(depth)?,
            b'A' => self.dense_array(depth)?,
            b'a' => self.sparse_array(depth)?,
            b';' => self.map(depth)?,
            b'\'' => self.set(depth)?,
            b'r' => self.error(depth)?,
            b'D' => {
                let milliseconds = self.double()?;
                if !milliseconds.is_finite() {
                    return Err(Error::new(self.ruby.exception_range_error(), "invalid Date").into());
                }
                let seconds = (milliseconds / 1e3).trunc();
                let microseconds = (milliseconds - seconds * 1e3) * 1e3;
                self.register(self.ruby.time_new(seconds as i64, microseconds as i64)?.as_value())
            }
            // Wrapper objects, such as `new Number(1)`.
            b'y' => self.register(self.ruby.qtrue().as_value()),
            b'x' => self.register(self.ruby.qfalse().as_value()),
            b'n' => {
                let value = self.double()?;
                let value = self.number(value)?;
                self.register(value)
            }
            b'z' => {
                let value = self.bigint()?;
                self.register(value)
            }
            b's' => {
                let value = self.padded_string()?;
                self.register(value)
            }
            b'R' => {
                let source = self.padded_string()?;
                self.varint()?;
                self.register(source)
            }
            b'B' | b'C' | b'~' => self.array_buffer(tag)?,
            b'^' => {
                let id = self.varint()?;
                if self.functions && id == MARKER {
                    return Ok(self.ruby.get_inner(self.classes.function).funcall("new", ())?);
                }
                let value = usize::try_from(id).ok().and_then(|id| self.pins.get(id));
                let value = value.ok_or(LoadError::Malformed("bad object reference"))?;
                let value = self.ruby.get_inner(value);
                self.view(value)?
            }
            _ => return Err(LoadError::Malformed("bad tag")),
        })
    }

    fn register(&self, value: Value) -> Value {
        self.pins.push(value);
        value
    }

    fn number(&self, value: f64) -> Load<Value> {
        const LIMIT: f64 = (1u64 << 63) as f64;
        if value.is_finite() && value == value.trunc() {
            if (-LIMIT..LIMIT).contains(&value) {
                return Ok((value as i64).into_value_with(self.ruby));
            }
            return Ok(self.ruby.float_from_f64(value).funcall("to_i", ())?);
        }
        Ok(self.ruby.float_from_f64(value).as_value())
    }

    fn bigint(&mut self) -> Load<Value> {
        let header = self.varint()?;
        let length = header >> 1;
        if length % 8 != 0 || header == 1 {
            return Err(LoadError::Malformed("bad bigint"));
        }
        let magnitude = self.take(length)?;
        if magnitude.len() > MAX_BIGINT_BYTES {
            return Err(LoadError::Malformed("bigint too big"));
        }
        Ok(rb::pack_integer(header & 1 == 1, magnitude)?.as_value())
    }

    fn string(&mut self, tag: u8) -> Load<Value> {
        let bytes = self.sized()?;
        let string = match tag {
            b'"' if bytes.is_ascii() => self.utf8(bytes),
            b'"' => self.utf8(bytes.iter().map(|b| *b as char).collect::<String>().as_bytes()),
            b'S' => self.utf8(bytes),
            _ => {
                if bytes.len() % 2 != 0 {
                    return Err(LoadError::Malformed("bad utf16 string size"));
                }
                let units = bytes.as_chunks::<2>().0.iter().map(|unit| u16::from_le_bytes(*unit));
                match char::decode_utf16(units).collect::<Result<String, _>>() {
                    Ok(string) => self.utf8(string.as_bytes()),
                    // Ruby strings in UTF-8 cannot hold half of a surrogate pair.
                    Err(_) => self.ruby.enc_str_new(bytes, self.classes.utf16le),
                }
            }
        };
        Ok(string.as_value())
    }

    fn utf8(&self, bytes: &[u8]) -> RString {
        self.ruby.enc_str_new(bytes, self.ruby.utf8_encindex())
    }

    fn padded_string(&mut self) -> Load<Value> {
        while self.accept(0)? {}
        match self.byte()? {
            tag @ (b'"' | b'S' | b'c') => self.string(tag),
            _ => Err(LoadError::Malformed("bad string")),
        }
    }

    fn array_buffer(&mut self, tag: u8) -> Load<Value> {
        let length = self.varint()?;
        if tag == b'~' {
            self.varint()?;
        }
        let bytes = self.take(length)?;
        let buffer = self.register(self.ruby.str_from_slice(bytes).as_value());
        self.view(buffer)
    }

    /// A view follows its buffer and has a number of its own. Ruby gets the whole buffer.
    fn view(&mut self, buffer: Value) -> Load<Value> {
        let padding = self.input.iter().take_while(|byte| **byte == 0).count();
        if self.input.get(padding) != Some(&b'V') {
            return Ok(buffer);
        }
        self.input = &self.input[padding + 1..];
        for _ in ["type", "offset", "length", "flags"] {
            self.varint()?;
        }
        Ok(self.register(buffer))
    }

    /// Reads properties up to `end` and returns how many there were.
    fn properties(
        &mut self,
        end: u8,
        depth: usize,
        mut each: impl FnMut(&mut Self, Value, Value) -> Load<()>,
    ) -> Load<u64> {
        let mut count = 0;
        while !self.accept(end)? {
            let key = self.key(depth)?;
            let value = self.value(depth + 1)?;
            each(self, key, value)?;
            count += 1;
        }
        Ok(count)
    }

    /// Property names repeat a lot, so make each string once.
    fn key(&mut self, depth: usize) -> Load<Value> {
        if self.peek()? != b'"' {
            return self.value(depth + 1);
        }
        self.byte()?;
        let bytes = self.sized()?;
        if let Some(key) = self.keys.get(bytes) {
            return Ok(self.ruby.get_inner(*key));
        }
        let key = if bytes.is_ascii() {
            self.utf8(bytes)
        } else {
            self.utf8(bytes.iter().map(|b| *b as char).collect::<String>().as_bytes())
        };
        let key = key.to_interned_str().as_value();
        self.keys.insert(bytes, key.into());
        Ok(key)
    }

    fn check(&mut self, expected: u64) -> Load<()> {
        if self.varint()? == expected { Ok(()) } else { Err(LoadError::Malformed("bad count")) }
    }

    fn object(&mut self, depth: usize) -> Load<Value> {
        let hash = self.ruby.hash_new();
        self.register(hash.as_value());
        let count = self.properties(b'{', depth, |_, key, value| {
            let key = if RString::from_value(key).is_some() { key } else { key.funcall("to_s", ())? };
            Ok(hash.aset(key, value)?)
        })?;
        self.check(count)?;
        Ok(hash.as_value())
    }

    fn dense_array(&mut self, depth: usize) -> Load<Value> {
        let length = self.varint()?;
        // Every element takes at least a byte, so a wrong length cannot reserve much memory.
        let array = self.ruby.ary_new_capa((length as usize).min(self.input.len()));
        self.register(array.as_value());
        for _ in 0..length {
            // A hole
            let value = if self.accept(b'-')? { self.ruby.qnil().as_value() } else { self.value(depth + 1)? };
            array.push(value)?;
        }
        let count = self.properties(b'$', depth, |_, _, _| Ok(()))?;
        self.check(count)?;
        self.check(length)?;
        Ok(array.as_value())
    }

    /// Leaves out the holes and any named properties.
    fn sparse_array(&mut self, depth: usize) -> Load<Value> {
        self.varint()?;
        let array = self.ruby.ary_new();
        self.register(array.as_value());
        let count = self.properties(b'@', depth, |_, key, value| {
            if Integer::from_value(key).is_some() {
                array.push(value)?;
            }
            Ok(())
        })?;
        self.check(count)?;
        self.varint()?;
        Ok(array.as_value())
    }

    fn map(&mut self, depth: usize) -> Load<Value> {
        let hash = self.ruby.hash_new();
        self.register(hash.as_value());
        let count = self.properties(b':', depth, |_, key, value| Ok(hash.aset(key, value)?))?;
        self.check(count * 2)?;
        Ok(hash.as_value())
    }

    fn set(&mut self, depth: usize) -> Load<Value> {
        let array = self.ruby.ary_new();
        self.register(array.as_value());
        while !self.accept(b',')? {
            array.push(self.value(depth + 1)?)?;
        }
        self.check(array.len() as u64)?;
        Ok(array.as_value())
    }

    fn error(&mut self, depth: usize) -> Load<Value> {
        let error: Value = self.ruby.get_inner(self.classes.script_error).funcall("allocate", ())?;
        self.register(error);
        let (mut message, mut stack, mut cause) = (None, None, None);
        loop {
            match self.byte()? {
                b'E' | b'F' | b'R' | b'S' | b'T' | b'U' => {}
                b'm' => message = RString::from_value(self.value(depth + 1)?),
                b's' => stack = RString::from_value(self.value(depth + 1)?),
                b'c' => cause = Some(self.value(depth + 1)?),
                b'.' => break,
                _ => return Err(LoadError::Malformed("bad error object")),
            }
        }
        let text = message.unwrap_or_else(|| self.ruby.str_new("JS exception"));
        if let Some(stack) = stack {
            text.cat("\n");
            text.buf_append(stack)?;
        }
        error.funcall::<_, _, Value>("initialize", (text,))?;
        if let Some(cause) = cause {
            let error = magnus::RObject::from_value(error).ok_or(LoadError::Malformed("bad error object"))?;
            error.ivar_set("@cause", cause)?;
        }
        Ok(error)
    }
}
