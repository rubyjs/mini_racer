//! An ArrayBuffer allocator that counts against `max_memory`.

use std::alloc::{Layout, alloc, alloc_zeroed, dealloc};
use std::ffi::c_void;
use std::ptr::null_mut;
use std::sync::Arc;

use v8::{RustAllocatorVtable, new_rust_allocator};

use super::memory::Memory;

struct Buffers(Arc<Memory>);

fn layout(size: usize) -> Option<Layout> {
    Layout::from_size_align(size.max(1), 16).ok()
}

pub fn allocator(memory: Arc<Memory>) -> v8::UniqueRef<v8::Allocator> {
    let buffers = Box::into_raw(Box::new(Buffers(memory)));
    // SAFETY: the allocator owns `buffers`, and `drop_buffers` frees it.
    unsafe { new_rust_allocator(buffers, &VTABLE) }
}

static VTABLE: RustAllocatorVtable<Buffers> = RustAllocatorVtable {
    allocate,
    allocate_uninitialized,
    free,
    drop: drop_buffers,
    max_allocation_size: Some(max_allocation_size),
};

impl Buffers {
    fn allocate(&self, size: usize, zeroed: bool) -> *mut c_void {
        let Some(layout) = layout(size) else { return null_mut() };
        if !self.0.take_buffer(size) {
            return null_mut();
        }
        // SAFETY: `layout` never has size zero.
        let data = unsafe { if zeroed { alloc_zeroed(layout) } else { alloc(layout) } };
        if data.is_null() {
            self.0.give_back_buffer(size);
        }
        data.cast()
    }
}

unsafe extern "C" fn allocate(buffers: &Buffers, size: usize) -> *mut c_void {
    buffers.allocate(size, true)
}

unsafe extern "C" fn allocate_uninitialized(buffers: &Buffers, size: usize) -> *mut c_void {
    buffers.allocate(size, false)
}

unsafe extern "C" fn free(buffers: &Buffers, data: *mut c_void, size: usize) {
    if let Some(layout) = layout(size).filter(|_| !data.is_null()) {
        // SAFETY: V8 returns what `allocate` gave it, with the same size.
        unsafe { dealloc(data.cast(), layout) };
        buffers.0.give_back_buffer(size);
    }
}

unsafe extern "C" fn drop_buffers(buffers: *const Buffers) {
    // SAFETY: undoes the `into_raw` in `allocator`.
    drop(unsafe { Box::from_raw(buffers.cast_mut()) });
}

unsafe extern "C" fn max_allocation_size(buffers: &Buffers) -> usize {
    buffers.0.max_buffer()
}
