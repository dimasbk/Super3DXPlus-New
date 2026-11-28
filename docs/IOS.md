# Building & Sideloading iOS (`.ipa`) from Windows

iOS apps require Apple's `iPhoneOS.sdk` and `ld64` linker, which only run on macOS. You can still build and install `Super3DXPlus-iOS.ipa` from a Windows PC using **GitHub Actions** (free macOS runners) and **Sideloadly** or **AltStore**.

## 1. Generate Arcade Sources on Windows

Because this repository does not include copyrighted arcade files, first generate the required C headers/sources from your own arcade dump on Windows:

```bat
python build.py gensrc C:\path\to\arcade_dump
python build.py data C:\path\to\arcade_dump
```

This creates:
- `src/phys/phys_rc.c`, `src/phys/rc_addr.h`, `src/cardb.h` (needed to compile)
- `data/` (converted textures, tracks, sounds, BGM, movies)

> **Important:** Keep any repository containing generated arcade sources **private** on GitHub.

## 2. Build the `.ipa` on GitHub Actions

1. Push your private repo (with `src/phys/phys_rc.c`, `src/phys/rc_addr.h`, `src/cardb.h`) to GitHub.
2. Open the **Actions** tab on GitHub and select **Build iOS IPA** (`.github/workflows/build-ios.yml`).
3. Click **Run workflow**.
4. When it finishes, download the **`Super3DXPlus-iOS`** artifact containing `Super3DXPlus-iOS.ipa`.

## 3. Sideload onto iPhone / iPad from Windows

1. Install **Sideloadly** (or **AltStore** + AltServer) on Windows.
2. Connect your iPhone/iPad via USB and trust the computer.
3. Drag `Super3DXPlus-iOS.ipa` into Sideloadly, enter your Apple ID, and click **Start**.
4. On iOS, go to **Settings > General > VPN & Device Management** and trust your Apple ID certificate.

## 4. Copy `data/` to Your iPhone / iPad

Since the `.ipa` from GitHub Actions is built without the ~1 GB `data/` folder embedded:

1. Connect your iPhone/iPad to Windows and open **Apple Devices** (or **iTunes**) -> **Files** -> **Super3DX+**.
2. Drag your converted `data` folder into **Super3DX+** (or use the iOS **Files** app to place `data/` inside **On My iPhone > Super3DX+**).
3. Launch **Super3DX+**. Saves are stored in `Documents/save`.
