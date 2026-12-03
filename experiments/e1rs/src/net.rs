// Raw socket bind with SO_REUSEADDR.  std's TcpListener always binds without
// it, and this service is restarted by control.sh while previous connections
// sit in TIME_WAIT — without SO_REUSEADDR the restart fails for a minute.

use std::io;
use std::net::{Ipv4Addr, TcpListener};
use std::os::unix::io::FromRawFd;

const AF_INET: i32 = 2;
const SOCK_STREAM: i32 = 1;
const SOL_SOCKET: i32 = 1;
const SO_REUSEADDR: i32 = 2;

#[repr(C)]
struct SockAddrIn {
    sin_family: u16,
    sin_port: u16,
    sin_addr: [u8; 4],
    sin_zero: [u8; 8],
}

extern "C" {
    fn socket(domain: i32, ty: i32, proto: i32) -> i32;
    fn setsockopt(fd: i32, level: i32, name: i32, val: *const i32, len: u32) -> i32;
    #[link_name = "bind"]
    fn c_bind(fd: i32, addr: *const SockAddrIn, len: u32) -> i32;
    #[link_name = "listen"]
    fn c_listen(fd: i32, backlog: i32) -> i32;
    fn close(fd: i32) -> i32;
}

pub fn listen(bind: &str) -> io::Result<TcpListener> {
    let (host, port) = bind
        .rsplit_once(':')
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "bind must be ip:port"))?;
    let ip: Ipv4Addr = host
        .parse()
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "bind ip must be IPv4"))?;
    let port: u16 = port
        .parse()
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "bad port"))?;

    let addr = SockAddrIn {
        sin_family: AF_INET as u16,
        sin_port: port.to_be(),
        sin_addr: ip.octets(),
        sin_zero: [0; 8],
    };

    unsafe {
        let fd = socket(AF_INET, SOCK_STREAM, 0);
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let one: i32 = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, 4);
        if c_bind(fd, &addr, std::mem::size_of::<SockAddrIn>() as u32) != 0 {
            let e = io::Error::last_os_error();
            close(fd);
            return Err(e);
        }
        if c_listen(fd, 64) != 0 {
            let e = io::Error::last_os_error();
            close(fd);
            return Err(e);
        }
        Ok(TcpListener::from_raw_fd(fd))
    }
}
