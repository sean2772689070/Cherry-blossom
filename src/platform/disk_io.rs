use std::{
    collections::BTreeMap,
    ffi::{c_char, c_void},
};

type CFRef = *const c_void;

#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOServiceMatching(name: *const c_char) -> *mut c_void;
    fn IOServiceGetMatchingServices(port: u32, matching: *mut c_void, iterator: *mut u32) -> i32;
    fn IOIteratorNext(iterator: u32) -> u32;
    fn IORegistryEntryGetRegistryEntryID(entry: u32, id: *mut u64) -> i32;
    fn IORegistryEntryCreateCFProperty(
        entry: u32,
        key: CFRef,
        allocator: CFRef,
        options: u32,
    ) -> CFRef;
    fn IOObjectRelease(object: u32) -> i32;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringCreateWithCString(allocator: CFRef, text: *const c_char, encoding: u32) -> CFRef;
    fn CFDictionaryGetTypeID() -> usize;
    fn CFNumberGetTypeID() -> usize;
    fn CFGetTypeID(value: CFRef) -> usize;
    fn CFDictionaryGetValue(dictionary: CFRef, key: CFRef) -> CFRef;
    fn CFNumberGetValue(number: CFRef, kind: isize, value: *mut c_void) -> bool;
    fn CFRelease(value: *mut c_void);
}

struct Object(u32);

impl Drop for Object {
    fn drop(&mut self) {
        unsafe { IOObjectRelease(self.0) };
    }
}

struct Property(CFRef);

impl Drop for Property {
    fn drop(&mut self) {
        unsafe { CFRelease(self.0.cast_mut()) };
    }
}

pub fn counters() -> Option<BTreeMap<u64, [u64; 2]>> {
    let key = |text: &std::ffi::CStr| {
        let value =
            unsafe { CFStringCreateWithCString(std::ptr::null(), text.as_ptr(), 0x0800_0100) };
        std::ptr::NonNull::new(value.cast_mut()).map(|value| Property(value.as_ptr()))
    };
    let statistics = key(c"Statistics")?;
    let read = key(c"Bytes (Read)")?;
    let write = key(c"Bytes (Write)")?;
    let mut iter = 0;
    // IOKit consumes the matching dictionary when looking up the services.
    let matching = unsafe { IOServiceMatching(c"IOBlockStorageDriver".as_ptr()) };
    if matching.is_null() || unsafe { IOServiceGetMatchingServices(0, matching, &mut iter) } != 0 {
        return None;
    }
    let iter = Object(iter);
    let mut disks = BTreeMap::new();
    loop {
        let service = unsafe { IOIteratorNext(iter.0) };
        if service == 0 {
            break;
        }
        let service = Object(service);
        let mut id = 0;
        if unsafe { IORegistryEntryGetRegistryEntryID(service.0, &mut id) } != 0 {
            continue;
        }
        let value = unsafe {
            IORegistryEntryCreateCFProperty(service.0, statistics.0, std::ptr::null(), 0)
        };
        if value.is_null() {
            continue;
        }
        let value = Property(value);
        if unsafe { CFGetTypeID(value.0) != CFDictionaryGetTypeID() } {
            continue;
        }
        let count = |key: &Property| {
            let number = unsafe { CFDictionaryGetValue(value.0, key.0) };
            let mut count = 0_i64;
            const SIGNED_64: isize = 4;
            if number.is_null()
                || unsafe { CFGetTypeID(number) != CFNumberGetTypeID() }
                || !unsafe {
                    CFNumberGetValue(number, SIGNED_64, std::ptr::from_mut(&mut count).cast())
                }
            {
                return None;
            }
            u64::try_from(count).ok()
        };
        if let (Some(read), Some(write)) = (count(&read), count(&write)) {
            disks.insert(id, [read, write]);
        }
    }
    (!disks.is_empty()).then_some(disks)
}
