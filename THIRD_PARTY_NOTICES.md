# Third-party notices

ZUN is released under the [Apache License 2.0](LICENSE). Third-party components retain their own licenses.

| Component | Terms and notices |
| --- | --- |
| Inter | [SIL Open Font License 1.1 and credits](docs/inter-LICENSE.txt) |
| Source Serif 4 | [SIL Open Font License 1.1 and credits](docs/serif-LICENSE.txt) |
| Rust standard library | Distribution builds include `COPYRIGHT-library.html` and the Rust `licenses` directory in `Contents/Resources/Notices`. |
| CLI dependencies | Versions are pinned in [Cargo.lock](Cargo.lock). The [packaging script](apps/zun-mac/notices.py) collects original MIT notices in `Rust-crates.txt`. |

Use `ZUN_PACKAGE=1 sh apps/zun-mac/build.sh` with Python 3 and the Rust documentation component for distribution.

Model weights, tokenizer files and separately installed runtimes such as llama.cpp are not bundled. The ZUN license does not override their terms.
