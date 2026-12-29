class Unpair < Formula
  desc "Menu bar app that disconnects idle Bluetooth devices so their batteries survive"
  homepage "https://github.com/vahid-almasi/unpair"
  url "https://github.com/vahid-almasi/unpair/archive/refs/tags/v0.2.0.tar.gz"
  # The tap (vahid-almasi/homebrew-tap) is the published copy; the release job prints the sha256 for it.
  sha256 "a473206f985052435003a2194b495c7aa69be9e4d958b0916fea574ee205d0f2"
  license "MIT"
  head "https://github.com/vahid-almasi/unpair.git", branch: "main"

  # Built from source on purpose: a locally compiled, ad-hoc signed app carries no quarantine flag,
  # so it opens without Gatekeeper prompts and without a paid Developer ID.
  # MenuBarExtra and SMAppService need macOS 13.
  depends_on macos: :ventura

  def install
    # Package.swift uses swift-tools-version 6.0: older Command Line Tools fail with a confusing error.
    swift_version = Utils.safe_popen_read("swift", "--version")[/Swift version (\d+)/, 1].to_i
    odie "Unpair needs Swift 6 or newer. Update the Command Line Tools: softwareupdate --list" if swift_version < 6

    ENV["VERSION"] = version.to_s
    # Build only for this Mac; the release zip is the universal build.
    ENV["ARCHS"] = ""
    ENV["OUT_DIR"] = (buildpath/"build").to_s
    # SwiftPM's own sandbox cannot nest inside Homebrew's build sandbox.
    ENV["SWIFT_BUILD_FLAGS"] = "--disable-sandbox"
    system "scripts/build-app.sh", "--no-zip"
    prefix.install "build/Unpair.app"
    # `unpair --status` prints paired devices and the signals Unpair sees.
    (bin/"unpair").write <<~SH
      #!/bin/bash
      exec "#{opt_prefix}/Unpair.app/Contents/MacOS/Unpair" "$@"
    SH
    chmod 0755, bin/"unpair"
    # Formulae cannot write to /Applications, so a helper copies the app to ~/Applications for the user.
    # A copy (not a symlink) keeps Spotlight, Launchpad and launch at login working.
    (bin/"unpair-install").write <<~SH
      #!/bin/bash
      set -euo pipefail
      dest="${1:-$HOME/Applications}"
      mkdir -p "$dest"
      if pgrep -xq Unpair; then
        # Quit cleanly so pending settings are written, then make sure it is gone.
        osascript -e 'quit app "Unpair"' >/dev/null 2>&1 || true
        sleep 1
        pkill -x Unpair || true
      fi
      rm -rf "$dest/Unpair.app"
      ditto "#{opt_prefix}/Unpair.app" "$dest/Unpair.app"
      echo "Installed $dest/Unpair.app"
      open "$dest/Unpair.app"
    SH
    chmod 0755, bin/"unpair-install"
  end

  def caveats
    <<~EOS
      Unpair.app was built into:
        #{opt_prefix}/Unpair.app

      Homebrew cannot put apps into /Applications. Copy it to ~/Applications
      (Spotlight, Launchpad and launch at login then work) and start it:
        unpair-install

      Or just run it in place:
        open #{opt_prefix}/Unpair.app

      Run `unpair-install` again after `brew upgrade unpair`, otherwise launch
      at login keeps starting the old copy in ~/Applications.

      Before `brew uninstall unpair`, switch off launch at login:
        unpair --unregister-login-item
    EOS
  end

  test do
    assert_predicate prefix/"Unpair.app/Contents/MacOS/Unpair", :executable?
    plist = prefix/"Unpair.app/Contents/Info.plist"
    assert_match "NSBluetoothAlwaysUsageDescription", plist.read
    assert_match version.to_s, plist.read
    system "codesign", "--verify", prefix/"Unpair.app/Contents/MacOS/Unpair"
  end
end
