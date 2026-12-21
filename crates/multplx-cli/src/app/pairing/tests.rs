use super::*;
use std::os::unix::fs::PermissionsExt;

const CODE: &str = "0123456789abcdef0123456789abcdef";

fn peer(stream: UnixStream, code: &str) -> Channel {
    Channel {
        stream,
        key: LessSafeKey::new(UnboundKey::new(&CHACHA20_POLY1305, code.as_bytes()).unwrap()),
        binding: vec![0; 16],
        sequence: 0,
    }
}

#[test]
fn endpoint_is_exclusive_private_and_removed_after_pairing() {
    let code = format!("{:032x}", u128::from_be_bytes(random().unwrap()));
    let (endpoint, listener) = Endpoint::bind(&code).unwrap();
    let path = endpoint.0.clone();
    assert_eq!(
        fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert!(Endpoint::bind(&code).is_err());
    let _stream = UnixStream::connect(path.join("pair")).unwrap();
    let _peer = listener.accept().unwrap();
    drop(endpoint);
    assert!(!path.exists());
}

#[test]
fn mutual_handshake_binds_both_peers_and_ordered_replies() {
    let (a, b) = UnixStream::pair().unwrap();
    a.set_nonblocking(true).unwrap();
    let task = std::thread::spawn(move || {
        let mut client = Channel::open(a, CODE).unwrap();
        assert!(!client.closed());
        assert_eq!(
            client.exchange(br#"{"action":"read"}"#).unwrap()["revision"],
            2
        );
    });
    let mut app = peer(b, CODE);
    app.stream.read_exact(&mut app.binding).unwrap();
    app.send(&[9; 16]).unwrap();
    app.binding.extend([9; 16]);
    assert_eq!(app.receive(16).unwrap(), ACK);
    assert_eq!(app.receive(1024).unwrap(), br#"{"action":"read"}"#);
    app.send(br#"{"revision":2}"#).unwrap();
    task.join().unwrap();
    assert!(app.closed());
}

#[test]
fn mismatched_key_stale_challenge_out_of_order_and_oversize_fail_closed() {
    for failure in 0..4 {
        let (a, b) = UnixStream::pair().unwrap();
        let mut sender = peer(a, CODE);
        let mut receiver = peer(
            b,
            if failure == 0 {
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            } else {
                CODE
            },
        );
        if failure == 1 {
            receiver.binding[0] ^= 1;
        }
        if failure == 2 {
            receiver.sequence = 1;
        }
        sender.send(b"secret").unwrap();
        assert!(receiver.receive(if failure == 3 { 4 } else { 16 }).is_err());
    }
}

#[test]
fn swift_frame_interoperates() {
    let (mut a, b) = UnixStream::pair().unwrap();
    let mut receiver = peer(b, CODE);
    let frame = "000000000000000000000000a62524a3c0c74f1c46629f02ba91c155573d7208eef9b5dbd2f715681716bd0efb";
    let bytes: Vec<_> = (0..frame.len())
        .step_by(2)
        .map(|n| u8::from_str_radix(&frame[n..n + 2], 16).unwrap())
        .collect();
    a.write_all(&(bytes.len() as u32).to_be_bytes()).unwrap();
    a.write_all(&bytes).unwrap();
    assert_eq!(receiver.receive(128).unwrap(), br#"{"action":"read"}"#);
}
