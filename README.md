# MobileDisk

Use an iPhone, iPad or Apple Vision Pro as extra disk space for a Mac. The app shares its
Documents folder, and a small Mac tool mounts it in Finder, over a **USB cable** (preferred) or
**Wi-Fi**.

Status: **prototype**. The protocol is unit-tested and a real mount works on a Mac with a
server running locally. It hasn't run on a device yet.

## How it works

- **The app** runs an NFSv3 server (written in Swift, in `MobileDiskKit/Sources/NFSServer`)
  that exports its Documents folder. NFS and its MOUNT protocol share one port, 49049.
- **Over USB**, the Mac reaches the app through `usbmuxd`, the same channel Xcode uses. The
  `mobiledisk` tool opens a local port on the Mac, forwards it to port 49049 on the device over
  the cable, and mounts `127.0.0.1` with the Mac's built-in NFS client. iOS doesn't let apps act
  as a USB drive, so the disk is a network volume carried over the cable.
- **Over Wi-Fi** (off by default), the app also listens on the network, advertises itself with
  Bonjour (`_mobiledisk._tcp`), and only accepts mounts of `/<access code>`. The code is shown
  in the app.
- **File handles** are an 8-byte secret chosen at launch plus the file's inode number. A client
  can only get one by mounting. Handles survive the app being suspended and resumed, but not
  the app quitting; after that, mount again.

### Limits

- The app must stay **open, in the foreground**. The screen stays on while sharing. When the
  app goes to the background it keeps serving for about 30 seconds, then pauses. A mounted Mac
  waits, and carries on when the app is back.
- NFSv3 has no extended attributes, so macOS stores them in `._name` files next to the
  originals. Hard links aren't supported.
- The iPhone's file system is case-sensitive, unlike a Mac's default.
- Wi-Fi traffic isn't encrypted. USB traffic never leaves the cable.

## Requirements

- Xcode 27 or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.39 or later
  (`brew install xcodegen`).
- iOS/iPadOS 18 or visionOS 2 or later. For fast USB: a device with USB 3, such as an iPhone 15
  Pro or later or a USB-C iPad Pro, with a USB 3 cable. (The cable that comes with an iPhone is
  USB 2.)

## Getting started

1. Copy the settings template. The copy is git-ignored, so your values stay out of the repo:

   ```sh
   cp Config/Secrets.example.xcconfig Config/Secrets.xcconfig
   ```

2. Edit `Config/Secrets.xcconfig` and set `APP_BUNDLE_IDENTIFIER` (a bundle ID you own) and
   `DEVELOPMENT_TEAM` (your Apple developer team ID).

3. Generate the Xcode project, open it, and run the `MobileDisk` scheme on your device:

   ```sh
   xcodegen generate
   open MobileDisk.xcodeproj
   ```

4. Build the Mac tool:

   ```sh
   cd MobileDiskKit && swift build -c release
   # the tool is MobileDiskKit/.build/release/mobiledisk
   ```

## Using it

1. In the app, turn on **Share disk**.
2. Connect the device with a cable (and trust the Mac if asked), then on the Mac:

   ```sh
   mobiledisk mount            # mounts at ~/MobileDisk and opens it in Finder
   ```

   Keep it running while you use the disk. Ctrl-C (or ejecting in Finder) unmounts. If the cable
   is pulled, it force-unmounts so Finder doesn't hang.

Other commands:

```sh
mobiledisk devices                               # devices usbmuxd can see
mobiledisk mount --wifi --code ABCD2345          # over Wi-Fi (code from the app)
mobiledisk mount --at ~/Somewhere --no-open
mobiledisk mount --image                         # disk-image mode (see below)
mobiledisk image delete X.sparsebundle           # delete a disk image from the device over USB
mobiledisk check --mb 256                        # talk NFS straight to the app over USB: create,
                                                 # write, read back, verify and time, no mount
mobiledisk serve ~/some/folder                   # run the server on the Mac, for testing
```

`check` bypasses the Mac's NFS client and macOS's network-volume permission, so it tells a server
problem apart from a Mac-side one.

Measured with an iPhone 15 Pro on a MacBook Pro (1 GB, 1 MB requests, 16 in flight):

| Link | Write | Read |
|---|---|---|
| USB 2 (480 Mb/s) | 31 MB/s | 31 MB/s |
| USB 3 (5 Gb/s) | 240 MB/s | 385 MB/s |

`system_profiler SPUSBHostDataType` shows the link speed. If a USB 3 cable still gives 480 Mb/s,
unlock the phone, replug, and try the plug the other way up: in our tests the iPhone only brought
up USB 3 unlocked, and in one orientation. `ioreg -r -c AppleTCControllerType10 -l` shows what
the port negotiated (`TransportsActive`).

### Disk-image mode

`mobiledisk mount --image` keeps an APFS sparse bundle (`MobileDisk.sparsebundle`) in the app's
Documents folder and attaches it as a removable disk in `/Volumes`. The share it lives on is
mounted out of sight at `~/.mobiledisk/share`. The image only takes space on the device as it
fills; `--size` sets its maximum (default: the device's free space when it's created).

The app's **Disk image** section manages images: it shows each image's space on the device and
its maximum size, sets the size for a new image, and has **Compact Now**, **Delete** and a
**Compact when ejecting** toggle. Creating and compacting need macOS's `hdiutil`, so the Mac tool
does the work. While it runs, it reports to the app every 2 seconds over a small control
channel on the same port (RPC program `0x20004D44`, JSON both ways; see `MobileDiskControl`),
and picks up the app's settings and requests. **Compact Now** on an attached image makes the Mac
eject it, compact it and attach it again. Space freed inside an image only returns to the
device after compacting.

The tool also reads the USB link speed from macOS (`mobiledisk devices`, the mount log, and a
warning at 480 Mb/s) and passes it to the app, which shows "Mac connected · USB 3 · 10 Gb/s".
iOS gives apps no way to read it themselves.

Use it for projects, git repositories and anything with many small files. The Mac's own APFS
handles files and metadata, so it behaves like a local disk (extended attributes, Spotlight,
file watching) and only 8 MB band files cross the cable. On the device you see band files, not
your files. Ctrl-C ejects the image, then unmounts the share.

Smoke test on an iPhone 15 Pro over a 10 Gb/s USB link:

| | Plain mount | Disk-image mode |
|---|---|---|
| Write 1 GB (`cp`) | ~210 MB/s | 222 MB/s |
| Create 1000 small files | 13–17 s | 0.19 s |
| Delete 1000 small files | 7–13 s | 0.05 s |

(The plain-mount small-file numbers were measured before the FSSTAT fix below, which should
improve them too.)

FSSTAT (free space) used to ask iOS for "available capacity for important usage" on every call,
which can take seconds; a disk image asks for free space constantly. It now answers at once from
a value refreshed in the background every 30 seconds. `MOBILEDISK_TRACE=1` logs every call with
its duration; calls over half a second are always logged.

To check a mount end to end (big file write/read speed, checksum, 1000 small files, renames,
deletes), run this in your own terminal:

```sh
Scripts/smoke-test.sh ~/MobileDisk 512
```

The first time, macOS may ask to let your terminal access network volumes.

## Testing

```sh
cd MobileDiskKit && swift test
```

The tests start the server on a temporary folder and send it raw NFS calls over TCP: reads and
writes, directory paging, renames with open handles, pipelined requests, forged handles, and the
access code.

To try the app without a device, run it in the iOS Simulator. The Simulator shares the Mac's
network, so the server is at `127.0.0.1:49049`:

```sh
mkdir -p ~/MobileDiskSim
mount_nfs -o vers=3,tcp,port=49049,mountport=49049,locallocks 127.0.0.1:/ ~/MobileDiskSim
```

## Next steps

- Measure USB throughput on a real device, and tune (fewer copies on reads, larger TCP buffers).
- An optional sparse bundle disk image on top of the share: a real APFS volume, with extended
  attributes and Spotlight, kept in 8 MB pieces on the device.
- A menu bar app on the Mac, in place of the command-line tool.
