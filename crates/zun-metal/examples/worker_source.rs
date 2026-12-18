use std::io::{self, Write};

fn main() -> io::Result<()> {
    let path = std::env::args_os()
        .nth(1)
        .ok_or_else(|| io::Error::other("missing output file"))?;
    std::fs::File::create_new(path)?.write_all(zun_metal::CHAT_WORKER.as_bytes())
}
