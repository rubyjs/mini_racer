//! `Snapshot`: a heap image that new contexts start from.

use std::cell::RefCell;

use magnus::scan_args::scan_args;
use magnus::typed_data::Obj;
use magnus::value::ReprValue;
use magnus::{DataTypeFunctions, Error, RClass, RString, Ruby, TypedData, Value};

use crate::classes::Classes;
use crate::context::{check_fork, check_string};
use crate::convert;
use crate::engine::snapshot::{self, SnapshotError};
use crate::gate::Operation;
use crate::rb;

#[derive(TypedData, DataTypeFunctions, Default)]
#[magnus(class = "MiniRacer::Snapshot", free_immediately)]
pub struct Snapshot(RefCell<Vec<u8>>);

impl Snapshot {
    pub fn blob(&self) -> Vec<u8> {
        self.0.borrow().clone()
    }

    fn replace(
        &self,
        ruby: &Ruby,
        classes: &Classes,
        make: impl FnOnce() -> Result<Vec<u8>, SnapshotError>,
    ) -> Result<(), Error> {
        check_fork(ruby, classes)?;
        let _operation = Operation::start(ruby, false)?;
        let blob = rb::without_gvl_uninterrupted(make)
            .map_err(|SnapshotError(message)| Error::new(ruby.get_inner(classes.snapshot_error), message))?;
        self.0.replace(blob);
        Ok(())
    }

    pub fn initialize(ruby: &Ruby, this: &Self, args: &[Value]) -> Result<(), Error> {
        let classes = Classes::get(ruby)?;
        let args = scan_args::<(), (Option<Value>,), (), (), (), ()>(args)?;
        let code = match args.optional.0.filter(|code| !code.is_nil()) {
            Some(code) => check_string(ruby, code)?,
            None => ruby.str_new(""),
        };
        let code = convert::text(classes, code);
        this.replace(ruby, classes, || snapshot::create(code))
    }

    pub fn warm_up(ruby: &Ruby, this: Obj<Self>, code: Value) -> Result<Obj<Self>, Error> {
        let classes = Classes::get(ruby)?;
        let code = convert::text(classes, check_string(ruby, code)?);
        this.replace(ruby, classes, || snapshot::warm_up(this.blob(), code))?;
        Ok(this)
    }

    pub fn dump(ruby: &Ruby, this: &Self) -> RString {
        ruby.str_from_slice(&this.0.borrow())
    }

    pub fn size(&self) -> usize {
        self.0.borrow().len()
    }

    pub fn load(ruby: &Ruby, class: RClass, blob: Value) -> Result<Obj<Self>, Error> {
        let classes = Classes::get(ruby)?;
        let blob = rb::bytes(check_string(ruby, blob)?);
        snapshot::validate(&blob)
            .map_err(|message| Error::new(ruby.get_inner(classes.snapshot_error), message))?;
        Ok(ruby.obj_wrap_as(Snapshot(RefCell::new(blob)), class))
    }
}
