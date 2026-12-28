#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
pub enum FanRequest {
    Automatic,
    Fixed(u16),
    Curve { start: u8, end: u8 },
}

#[derive(serde::Deserialize, serde::Serialize)]
pub enum FanCommand {
    Status,
    Set(FanRequest),
    Renew(FanRequest),
}

pub const SOCKET: &str = "/var/run/local.sean.MiniCare.fan.sock";
