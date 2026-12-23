//! What Ruby threads and workers send each other. Only owned Rust data, never a `Value` or a V8 handle.

/// Text in the encoding it had in Ruby. V8 does the conversion.
#[derive(Debug, Clone)]
pub enum Text {
    Utf8(Vec<u8>),
    Latin1(Vec<u8>),
    Utf16(Vec<u16>),
}

pub enum Request {
    Attach { path: Text, callback: u32 },
    Call { path: Text, arguments: Vec<u8>, wait: bool },
    Eval { source: Text, filename: Text, wait: bool, module: bool },
    HeapStats,
    HeapSnapshot,
    MicrotaskCheckpoint,
    PumpMessageLoop,
    LowMemory,
}

pub enum Event {
    Callback { callback: u32, arguments: Data },
    Reply(Reply),
}

/// A value in V8's structured clone format.
#[derive(Debug)]
pub struct Data {
    pub bytes: Vec<u8>,
    /// Structured clone rejects functions. If this is true, `bytes` holds `[marker, value]`, and
    /// each reference to the marker in the value stands for a function.
    pub functions: bool,
}

pub enum Payload {
    Nothing,
    Bool(bool),
    Value(Data),
    Stats(Vec<(&'static str, usize)>),
    Bytes(Vec<u8>),
}

pub type Reply = Result<Payload, Failure>;

#[derive(Debug)]
pub enum Failure {
    Script {
        kind: Kind,
        message: String,
        stack: String,
        /// A copy of what the script threw.
        value: Option<Data>,
    },
    /// An exception that Ruby raised earlier and JavaScript let through.
    Ruby(u32),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Internal,
    OutOfMemory,
    Parse,
    Runtime,
    Terminated,
    /// The request cannot work. Ruby gets the same class as for `Runtime`.
    Refused,
}

impl Failure {
    pub fn new(kind: Kind, message: impl Into<String>) -> Self {
        Failure::Script { kind, message: message.into(), stack: String::new(), value: None }
    }

    pub fn internal(message: impl Into<String>) -> Self {
        Self::new(Kind::Internal, message)
    }

    pub fn terminated() -> Self {
        Self::new(Kind::Terminated, "terminated")
    }
}

pub type CallbackResult = Result<Vec<u8>, CallbackError>;

pub struct CallbackError {
    /// `None` if Ruby is unwinding and will not raise a stored exception.
    pub exception: Option<u32>,
    pub message: Vec<u8>,
}
