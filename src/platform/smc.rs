use std::ffi::{c_char, c_void};

#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOServiceMatching(name: *const c_char) -> *mut c_void;
    fn IOServiceGetMatchingService(port: u32, matching: *mut c_void) -> u32;
    fn IOServiceOpen(service: u32, task: u32, kind: u32, connect: *mut u32) -> i32;
    fn IOObjectRelease(object: u32) -> i32;
    fn IOServiceClose(connect: u32) -> i32;
    fn IOConnectCallStructMethod(
        connect: u32,
        selector: u32,
        input: *const c_void,
        input_size: usize,
        output: *mut c_void,
        output_size: *mut usize,
    ) -> i32;
    static mach_task_self_: u32;
}

#[derive(Default)]
#[repr(C)]
struct Version {
    major: u8,
    minor: u8,
    build: u8,
    reserved: u8,
    release: u16,
}

#[derive(Default)]
#[repr(C)]
struct PowerLimit {
    version: u16,
    length: u16,
    cpu: u32,
    gpu: u32,
    memory: u32,
}

#[derive(Default)]
#[repr(C)]
struct KeyInformation {
    size: u32,
    kind: u32,
    attributes: u8,
}

#[derive(Default)]
#[repr(C)]
struct Parameter {
    key: u32,
    version: Version,
    limits: PowerLimit,
    information: KeyInformation,
    result: u8,
    status: u8,
    command: u8,
    number: u32,
    bytes: [u8; 32],
}

const _: () = assert!(size_of::<Parameter>() == 80);

pub struct Connection(u32);

impl Connection {
    pub fn open() -> Option<Self> {
        // The system consumes the matching dictionary. The service reference
        // and the connection are separate IOKit resources.
        unsafe {
            let matching = IOServiceMatching(c"AppleSMC".as_ptr());
            if matching.is_null() {
                return None;
            }
            let service = IOServiceGetMatchingService(0, matching);
            if service == 0 {
                return None;
            }
            let mut connection = 0;
            let result = IOServiceOpen(service, mach_task_self_, 0, &mut connection);
            IOObjectRelease(service);
            (result == 0).then_some(Self(connection))
        }
    }

    pub fn number(&self, key: [u8; 4]) -> Option<f64> {
        let key = u32::from_be_bytes(key);
        let info = self.call(&Parameter {
            key,
            command: 9,
            ..Parameter::default()
        })?;
        let count = info.information.size;
        if count == 0 || count > 32 {
            return None;
        }
        let reply = self.call(&Parameter {
            key,
            information: KeyInformation {
                size: count,
                ..KeyInformation::default()
            },
            command: 5,
            ..Parameter::default()
        })?;
        let bytes = reply.bytes;
        match (&info.information.kind.to_be_bytes(), count) {
            (b"ui8 ", 1) => Some(bytes[0].into()),
            (b"ui16", 2) => Some(u16::from_be_bytes(bytes[..2].try_into().ok()?).into()),
            (b"fp2e", 2) => {
                Some(f64::from(u16::from_be_bytes(bytes[..2].try_into().ok()?)) / 16_384.)
            }
            (b"fpe2", 2) => Some(f64::from(u16::from_be_bytes(bytes[..2].try_into().ok()?)) / 4.),
            (b"sp78", 2) => Some(f64::from(i16::from_be_bytes(bytes[..2].try_into().ok()?)) / 256.),
            (b"flt ", 4) => Some(f32::from_le_bytes(bytes[..4].try_into().ok()?).into()),
            _ => None,
        }
    }

    #[cfg(feature = "fan-helper")]
    #[allow(
        dead_code,
        reason = "Only the isolated fan binary may issue SMC writes"
    )]
    pub fn set(&self, key: [u8; 4], value: f64) -> bool {
        let key = u32::from_be_bytes(key);
        let Some(info) = self.call(&Parameter {
            key,
            command: 9,
            ..Parameter::default()
        }) else {
            return false;
        };
        let mut bytes = [0_u8; 32];
        let length = info.information.size;
        match (&info.information.kind.to_be_bytes(), length) {
            (b"ui8 ", 1) if (0.0..=255.0).contains(&value) => bytes[0] = value as u8,
            (b"ui16", 2) if (0.0..=65535.0).contains(&value) => {
                bytes[..2].copy_from_slice(&(value as u16).to_be_bytes())
            }
            (b"fpe2", 2) if (0.0..=16383.0).contains(&value) => {
                bytes[..2].copy_from_slice(&((value * 4.0).round() as u16).to_be_bytes())
            }
            (b"flt ", 4) if value.is_finite() => {
                bytes[..4].copy_from_slice(&(value as f32).to_le_bytes())
            }
            _ => return false,
        }
        self.call(&Parameter {
            key,
            command: 6,
            bytes,
            information: KeyInformation {
                size: length,
                ..KeyInformation::default()
            },
            ..Parameter::default()
        })
        .is_some()
    }

    fn call(&self, input: &Parameter) -> Option<Parameter> {
        let mut output = Parameter::default();
        let mut length = size_of::<Parameter>();
        // Both buffers have the layout and extent expected by AppleSMC.
        let result = unsafe {
            IOConnectCallStructMethod(
                self.0,
                2,
                std::ptr::from_ref(input).cast(),
                size_of::<Parameter>(),
                std::ptr::from_mut(&mut output).cast(),
                &mut length,
            )
        };
        (result == 0 && length == size_of::<Parameter>() && output.result == 0).then_some(output)
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        // This object owns the connection created by IOServiceOpen.
        unsafe {
            IOServiceClose(self.0);
        }
    }
}
