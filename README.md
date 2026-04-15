# Close2Quit

Close2Quit is a lightweight macOS utility that makes app closing behave more like Windows and Linux.

On macOS, clicking the red close button usually closes a window but leaves the app running. Close2Quit changes that behavior for the apps you choose: when the last normal window of an app is closed, Close2Quit quits that app too.

## What It Does

- Quits an app when its last normal window is closed
- Does not quit an app if it still has multiple windows open
- Lets you choose between:
  - `All apps except the following`
  - `Only the following apps`
- Runs quietly in the background
- Can launch automatically at login
- Can optionally show a menu bar control

## Why It Exists

If you come from Windows or Linux, macOS app behavior can feel strange: closing a window often does not close the app.

Close2Quit makes macOS feel more natural if you prefer the Windows/Linux model where closing the last window usually means the app is done.

## How It Works

Close2Quit uses macOS Accessibility APIs to observe app window changes. When a monitored app goes from one normal window to zero normal windows, Close2Quit sends that app a normal quit request.

It does not:

- force quit apps
- quit apps that still have other normal windows open
- apply its own close-to-quit behavior to Close2Quit itself

## Features

- Lightweight native macOS app built in Swift
- Modern minimal dashboard
- Optional menu bar access
- Launch at login support
- Per-app include/exclude rules
- Silent background operation

## Requirements

- macOS 14 or later
- Accessibility permission enabled for Close2Quit

## Installation

1. Go to the [Releases](https://github.com/ismailhrifat/Close2Quit.git/releases) page and download the latest `Close2Quit.dmg`.
2. Open the DMG.
3. Drag the `Close2Quit.app` icon into your Applications folder.

## Initial Setup (Required)

Because Close2Quit is currently an unsigned indie project, macOS might say the app is "damaged" when you first try to open it.

To fix this:

1. Open Terminal.
   Press `Command + Space`, type `Terminal`, and press Enter.
2. Run this command:

```bash
sudo xattr -rd com.apple.quarantine /Applications/Close2Quit.app
```

3. Enter your Mac password when prompted.
4. Open Close2Quit from your Applications folder or Launchpad.

## First Launch

When you first open Close2Quit:

1. The app shows a simple permission screen
2. Click the Accessibility permission button
3. Approve Close2Quit in System Settings
4. Return to the app and configure your rules

## Usage

1. Open Close2Quit
2. Grant Accessibility permission
3. Choose whether you want:
   - `All apps except the following`
   - `Only the following apps`
4. Add apps to your list
5. Optionally enable:
   - `Open at Login`
   - `Show in Menu Bar`

After setup, Close2Quit can run silently in the background.

## Menu Bar

If menu bar mode is enabled, you can:

- turn Close2Quit on or off
- toggle launch at login
- show or hide the menu bar item
- open the main app window

## Notes

- Close2Quit is designed for direct distribution, not the Mac App Store
- Accessibility permission is required for the app to work
- Behavior depends on how each app exposes its windows to macOS Accessibility

## Built With

- Swift
- SwiftUI
- AppKit
- ServiceManagement
- macOS Accessibility APIs

## License

Add your preferred license here.
