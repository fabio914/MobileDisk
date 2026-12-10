# MobileDisk

Use an iPhone, iPad or Apple Vision Pro as extra disk space for a Mac. The app shares its
Documents folder, and the MobileDisk Mac app (a menu bar app) mounts it in Finder, over a **USB
cable** (preferred) or **Wi-Fi**. The Mac app can also keep **disk images** on the device: real
APFS volumes, much faster for projects with many small files.

Status: **prototype**, tested with an iPhone 15 Pro on a MacBook Pro.

## How it works

- **The device app** runs an NFSv3 server (written in Swift, in
  `MobileDiskKit/Sources/NFSServer`) that exports its Documents folder. NFS and its MOUNT
  protocol share one port, 49049.
- **The Mac app** (`MacApp/`, built on `MobileDiskKit/Sources/MobileDiskMac`) finds devices,
  mounts their Documents folder with the Mac's built-in NFS client, and creates, attaches,
  compacts and deletes disk images on them.
- **Over USB**, the Mac uses the **USB network link**: a plugged-in iPhone or iPad brings up an
  Ethernet-over-USB interface to the Mac, and the Mac mounts the device's address on it directly
  (see [The USB network link](#the-usb-network-link)). iOS doesn't let apps act as a USB drive,
  so the disk is a network volume carried over the cable.
- **If there's no USB network link** (or it stops answering), the Mac falls back to `usbmuxd`
  itself: it opens a local port, forwards it to port 49049 on the device over the cable, and
  mounts `127.0.0.1`. That works too, but usbmuxd caps throughput (see Performance). The Mac
  app shows "· direct" next to the link speed when it uses the USB network link.
- **Over Wi-Fi** (off by default), the device app also listens on the network, advertises itself
  with Bonjour (`_mobiledisk._tcp`), and only accepts mounts of `/<access code>`. The code is
  shown in the app; the Mac app asks for it once and keeps it in the Keychain.
- **File handles** are an 8-byte secret chosen at launch plus the file's inode number. A client
  can only get one by mounting. Handles survive the app being suspended and resumed, but not
  the app quitting; after that, mount again.
- **A control channel** on the same port (RPC program `0x20004D44`, JSON both ways; see
  `MobileDiskControl`): every 2 seconds the Mac reports its connection, USB link speed and
  what's mounted, and the device answers with its name. The device app shows "Mac connected ·
  USB 3 · 10 Gb/s". iOS gives apps no way to read the link speed themselves. To trusted
  (usbmuxd) connections only, the app also sends its access code and link-local addresses, for
  the USB network link.

### The USB network link

Nothing looks for a fixed interface name: the name differs between Macs and devices, and with
the order things were plugged in (`en9` on one Mac, `en12` on another). Each time the Mac
connects to a device over USB:

1. **Find the interface.** `USBNetworkLink.interfaces(udid:)` goes through the Mac's Ethernet
   interfaces and walks up the IOKit registry from each to the USB device it belongs to. It
   keeps those whose USB serial number is the device's UDID without the dash, which is the same
   match used for the link speed. It skips `anri…`, the restricted interface Xcode's device
   tunnel uses on the same cable. With two devices plugged in, each matches its own interface.
2. **Ask the app.** Over `usbmuxd` (a trusted connection), the control channel returns the
   app's access code and its IPv6 link-local addresses (`fe80::…`). Every interface gets one of
   these on its own, with no network setup. The device's interface names don't matter.
3. **Connect.** The Mac tries each address scoped to the interface, `fe80::…%en9`, for a
   second each, and uses the first that answers. It mounts `[fe80::…%en9]:/<access code>` with
   the Mac's NFS client, and sends its own NFS calls (disk images, status) the same way.

The device's address can change when it's replugged. The Mac app treats a replugged device as a
new connection and finds the address again. If the link stops answering, the Mac uses usbmuxd
and looks for the link again at most every 15 seconds. If a mount over the link fails, it mounts
through usbmuxd instead. An older device app doesn't send its addresses, so the Mac stays on
usbmuxd. `mobiledisk devices` shows the interface each device has.

On the device, the app listens on every interface and decides per connection: loopback
(usbmuxd) is trusted, a wired interface (the USB link) is accepted with the access code even
with Wi-Fi sharing off, and anything else needs Wi-Fi sharing on. Both iOS and macOS may ask
for Local Network permission for this. If the Mac's is declined, the Mac app uses usbmuxd.

### Limits

- The device app must stay **open, in the foreground**. The screen stays on while sharing. When
  the app goes to the background it keeps serving for about 30 seconds, then pauses. A mounted
  Mac waits, and carries on when the app is back.
- The Mac app must stay **running while anything is mounted**: it carries the USB connection,
  and it force-unmounts if the device goes away so Finder doesn't hang. Quitting it ejects
  everything first (or says what's still in use).
- NFSv3 has no extended attributes, so on the Documents mount macOS stores them in `._name` files
  next to the originals. Hard links aren't supported. Disk images don't have these limits.
- The device's file system is case-sensitive, unlike a Mac's default.
- Wi-Fi traffic isn't encrypted. USB traffic never leaves the cable.
- The app treats any wired interface as the USB link. On an iPad with an Ethernet adapter, that
  means computers on that wired network can mount it with the access code even with Wi-Fi
  sharing off.
- The Mac app isn't sandboxed (it talks to `usbmuxd` and runs `mount_nfs`, `diskutil` and
  `hdiutil`), so it can't go on the Mac App Store.

## Requirements

- Xcode 27 or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.39 or later
  (`brew install xcodegen`).
- macOS 14 or later; iOS/iPadOS 18 or visionOS 2 or later.
- For fast USB: a device with USB 3, such as an iPhone 15 Pro or later or a USB-C iPad Pro, with
  a USB 3 cable. (The cable that comes with an iPhone is USB 2.)

## Getting started

1. Copy the settings template. The copy is git-ignored, so your values stay out of the repo:

   ```sh
   cp Config/Secrets.example.xcconfig Config/Secrets.xcconfig
   ```

2. Edit `Config/Secrets.xcconfig` and set `APP_BUNDLE_IDENTIFIER` (a bundle ID you own) and
   `DEVELOPMENT_TEAM` (your Apple developer team ID). The Mac app uses
   `$(APP_BUNDLE_IDENTIFIER).mac`.

3. Generate the Xcode project and open it:

   ```sh
   xcodegen generate
   open MobileDisk.xcodeproj
   ```

4. Run the `MobileDisk` scheme on your device, and the `MobileDiskMac` scheme on your Mac. Both
   schemes run optimized builds: the server is much slower unoptimized.

## Using it

1. On the device, open MobileDisk and turn on **Share disk**.
2. On the Mac, open MobileDisk. It lives in the menu bar (an external-drive icon), with no Dock
   icon.
3. Connect the device with a cable (and trust the Mac if asked). It appears in the menu with its
   USB link speed. A locked iPhone doesn't use the cable for data; the menu notices (from the
   port's USB Power Delivery state) and asks you to unlock it.
4. Choose **Mount** next to App's Documents to open the device app's Documents folder in Finder (at
   `~/MobileDisk`), or create and attach a disk image (below).

For **Wi-Fi**, turn on **Also share over Wi-Fi** in the device app. The device appears in the
Mac app's menu; enter the access code shown on the device. A device that's connected both ways
is shown once, over USB. **Disconnect** ejects everything from a Wi-Fi device and stops using it
until you choose **Connect**.

The device app shows, under **Over USB** and **Over Wi-Fi**, whether a Mac is connected that way
(with the USB link speed) and what it has mounted.

The first time it mounts something, macOS may ask to let MobileDisk access network volumes. On
macOS 15 and later it also asks for local network access, for Wi-Fi; until that's allowed, the
menu says so and Wi-Fi devices don't appear (Privacy & Security › Local Network in System
Settings).

The menu also has **Compact disk images when ejecting** and **Open at login**.

### Disk images

A disk image is an APFS sparse bundle stored in the device's Documents folder (for example
`Projects.sparsebundle`) and attached on the Mac as a removable disk in `/Volumes`. It only
takes space on the device as it fills, up to the maximum size you choose. In the Mac app's menu:

- **New…** creates one: a name, a maximum size (up to the device's free space), and whether to
  attach it straight away. The Mac formats it as APFS; iOS has no tools to do that.
- **Attach** / **Eject**, and **Show** to open it in Finder. One image is attached at a time.
- **Compact Now** (in the ⋯ menu) gives space freed inside the image back to the device. An
  attached image is ejected, compacted and attached again. With **Compact disk images when
  ejecting**, this happens after every eject.
- **Delete…** removes an image that isn't attached, after asking.

Each image shows the space it takes on the device and its maximum size.

Use disk images for projects, git repositories and anything with many small files. The Mac's own
APFS handles files and metadata, so an image behaves like a local disk (extended attributes,
Spotlight, file watching) and only 8 MB band files cross the cable. To do this, the Mac app
mounts the device's Documents folder out of sight at `~/.mobiledisk/<device>/share`. On the
device you see band files, not your files.

## The `mobiledisk` command-line tool

The same Mac code as a command-line tool, for scripting and diagnostics:

```sh
cd MobileDiskKit && swift build -c release
# the tool is MobileDiskKit/.build/release/mobiledisk
```

```sh
mobiledisk devices                               # devices usbmuxd can see, link speeds and
                                                 # USB network interfaces
mobiledisk mount                                 # mount Documents at ~/MobileDisk until Ctrl-C
mobiledisk mount --at ~/Somewhere --no-open
mobiledisk mount --image Projects --size 200g    # attach a disk image (creating it if needed)
mobiledisk mount --image --compact-on-eject
mobiledisk browse                                # watch for devices sharing over Wi-Fi
mobiledisk images                                # list disk images on the device
mobiledisk image create Projects --size 64g
mobiledisk image compact Projects
mobiledisk image delete Projects
mobiledisk check --mb 256                        # talk NFS straight to the app over USB: create,
                                                 # write, read back, verify and time, no mount
                                                 # (--usbmux: through usbmuxd;
                                                 #  --host <address> --code <code>: any link)
mobiledisk serve ~/some/folder                   # run the server on the Mac, for testing
```

Over USB, commands use the USB network link when there is one; add `--usbmux` to go through
usbmuxd instead. Add `--wifi --code ABCD2345` to `mount`, `images` and `image` to use Wi-Fi
(with `--host` to skip Bonjour). Ctrl-C or ejecting in Finder ends a `mount`. Don't run the tool and the Mac app on the
same device at the same time.

`images`, `image create`, `compact` and `delete`, and `check` talk NFS directly. They bypass the
Mac's NFS client and macOS's network-volume permission, so they also tell a server problem apart
from a Mac-side one.

## Performance

Measured with an iPhone 15 Pro on a MacBook Pro through usbmuxd, before the USB network link
(`mobiledisk check`, 1 GB, 1 MB requests, 16 in flight):

| Link | Write | Read |
|---|---|---|
| USB 2 (480 Mb/s) | 31 MB/s | 31 MB/s |
| USB 3 (5 Gb/s) | 240 MB/s | 385 MB/s |
| USB 3 (10 Gb/s) | 234 MB/s | 599 MB/s |

Smoke test over a 10 Gb/s USB link:

| | Documents mount | Disk image |
|---|---|---|
| Write 1 GB (`cp`) | ~210 MB/s | 222 MB/s |
| Read 1 GB | ~140 MB/s | – |
| Create 1000 small files | 13–17 s | 0.19 s |
| Delete 1000 small files | 7–13 s | 0.05 s |

The Documents-mount small-file numbers were measured before the FSSTAT fix below, which should
improve them. Reads through Finder are slower than `check`'s direct reads, likely because of how
the Mac's NFS client issues them. Wi-Fi is much slower than USB 3 and varies with the network.

### Where the limit is

Our server isn't it: `mobiledisk serve` on the Mac, tested with `check --via`, does about
4,300 MB/s write and 4,150 MB/s read over loopback. Newer devices (iPhone 18 Pro, M5 iPad) give
about the same `check` numbers as the iPhone 15 Pro, so the device isn't either. That points at
usbmuxd, which carries every byte between the Mac and the device in user space.

So the Mac now uses the USB network link (an `AppleUSBNCM11Data` interface), which skips
usbmuxd. iPhone 15 Pro, `mobiledisk check` against `check --usbmux`:

| USB 3 (10 Gb/s), 1 GB | Write | Read | Round trip | Small file (create+write+commit+remove) |
|---|---|---|---|---|
| USB network link | 792–810 MB/s | 817–826 MB/s | 0.26 ms | ~1.2 ms |
| usbmuxd | 154–253 MB/s | 244–440 MB/s | 1.6–1.7 ms | ~14 ms |

| USB 2 (480 Mb/s), 128 MB | Write | Read | Round trip | Small file |
|---|---|---|---|---|
| USB network link | 34–36 MB/s | 39–40 MB/s | 0.35–0.6 ms | ~1.3–1.6 ms |
| usbmuxd | 22–32 MB/s | 29–32 MB/s | 1.2–2 ms | ~13 ms |

The usbmuxd numbers also vary a lot from run to run; the direct ones don't. The tables above
this section were measured through usbmuxd.

If a USB 3 cable still gives 480 Mb/s (the Mac app shows it in orange), unlock the device,
replug, and try the plug the other way up: in our tests the iPhone only brought up USB 3
unlocked, and in one orientation. `system_profiler SPUSBHostDataType` shows the link speed, and
`ioreg -r -c AppleTCControllerType10 -l` what the port negotiated (`TransportsActive`).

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

## App icons

`Scripts/make-icons.swift` draws the icons (a drive floating in front of a soft gradient) with
Core Graphics and writes them into the asset catalogs: one image for iOS and iPadOS, a layered
icon for visionOS (gradient at the back, drive in front, so it floats with parallax), and the
macOS sizes in the standard rounded square. To change them, edit the script and run
`swift Scripts/make-icons.swift`.

## Testing

```sh
cd MobileDiskKit && swift test
```

The tests start the server on a temporary folder and send it raw NFS calls over TCP: reads and
writes, directory paging, renames with open handles, pipelined requests, forged handles, and the
access code.

To try the device app without a device, run it in the iOS Simulator. The Simulator shares the
Mac's network, so the server is at `127.0.0.1:49049`:

```sh
mkdir -p ~/MobileDiskSim
mount_nfs -o vers=3,tcp,port=49049,mountport=49049,locallocks 127.0.0.1:/ ~/MobileDiskSim
```

## Next steps

- Re-measure the Documents mount after the FSSTAT fix; measure Wi-Fi.
- Auto-mount per device when it connects.
- Notarized builds of the Mac app for sharing outside Xcode.

## License

MIT. See [LICENSE](LICENSE).
