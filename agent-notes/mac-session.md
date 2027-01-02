# Notes of mac-session

## MAC-19: edits of an open editor when the session is lost

- The open editor now belongs to `AppEnvironment.editors` (`OpenEditors` in
  `RootView.swift`), by account. An account is the exact address and the exact
  user name. The sign in screen says which user has to sign in where to go on.
- Another account, or the same user at another address of the same NAS, does not
  get the editor. The edits wait in memory, and Quit asks about them.
- A save that is still rendering while another sign in happens uploads nothing
  (`PhotosCoreClient.saveEditedPhoto(epoch:)`). The core takes its session once,
  at the start of that call, so an upload that has started stays in its account.
- The edits live in memory only. A crash loses them, as before.
- The setter of the sheet binding does nothing on purpose. In the test SwiftUI
  never wrote nil to it when the library view went away, so that part is a
  precaution and has no failing test.

## REV-F1: sign in again without the user

Read from the code, not tried against a NAS:

- Stored with "Remember me": the session (sid, SynoToken, user name, device id,
  address) and the device token, both in the Keychain of this Mac only. The
  address and the user name are also in the preferences.
- The password is never stored. The login form drops it after a sign in.
- `SYNO.API.Auth` login in `core/synology-api/src/auth.rs` always sends the
  password. The device token only replaces the two factor code. So a silent sign
  in is not possible with what is stored, and nothing was built.

Decision for the user:

1. Leave it. After an expiry the form has the address and the user name filled
   in and asks for the password, without a code thanks to the device token.
2. Keep the password in memory until the app quits or the user signs out. It
   helps only when a session expires while the app runs, not at launch.
3. Store the password in the Keychain, this device only, with its own opt in
   ("Sign in again automatically"), and remove it at sign out. It is a secret
   that opens the whole NAS account, unlike a session that expires.

Recommended: 1. With 2 or 3: at most one try per expiry, none after an explicit
sign out, and a failure leads to the form.

## MAC-14: a request that goes on after a cancel

- `ActionStatus.run` answers at once and drops the late result. The request
  itself runs on: the generated Swift code never cancels the Rust future when
  the Swift task is cancelled (`uniffiRustCallAsync` has no cancellation
  handler and the library exports are not used for it).
- To really stop it the core would need something like this, for the calls that
  can take long:

  ```rust
  #[derive(uniffi::Object)]
  pub struct CancelToken { /* tokio_util CancellationToken or a watch channel */ }
  #[uniffi::export]
  impl CancelToken {
      #[uniffi::constructor] pub fn new() -> Arc<Self>;
      pub fn cancel(&self);
  }
  async fn download_original(&self, space, unit_id, cache_key, cancel: Option<Arc<CancelToken>>)
  ```

  With a `select!` around the request, a new `CoreError::Cancelled`, and the
  partial file removed. Reads only. A delete, an upload or an album change must
  not be cut off, because then nobody knows what the NAS did.

## Hookups for the grid, the cache and the settings

- f81dea2: tile size between launches, the number of photos in the window's subtitle, and
  the notice for a lost selection. An open map group has no subtitle: its title has the number.
- 3fac004: the cache of originals knows the sign in, Save a Copy uses that cache. That Save
  a Copy is given this cache is checked by the compiler only: its test would open a folder panel.
- 9e200ad: the chosen theme, set when `RootView` appears. The screen for an index that cannot
  be opened follows macOS.

## The unit test host (d723624)

- It opened the real index and cache folder, and read the real settings. Now a new folder
  below the temporary folder per run, and `UserDefaults.app`, a store of its own. When the
  folder cannot be made nothing is opened at all.
- New code must use `UserDefaults.app`, not `.standard`. That `app` is not `.standard` in a
  test run is asserted, but was not seen failing: that would need the real settings.
- The temporary folders stay until macOS clears them.
- The UI test target is not covered: it launches the app as a normal launch does.

## MAC-13, tests for the wiring in RootView

- Rules now in small types: `MapModel.left`, `AutoSyncGate.Screen`, `LibraryProblem`,
  `OpenPhoto`, `ActionTarget`, `OpenEditors.closeUnlessItAsks` (sign out, sidebar).
- `HostedLibrary` in `RootRouterTests.swift` puts the real `LibraryView` over a fake NAS in an
  invisible window and returns its grid controller. Use it for wiring.
- It cannot read text on screen: SwiftUI builds no accessibility tree inside a unit test. So
  the texts on screen (sync notice, kept edits on the sign in screen) are tested as values only.
- Still without a test: that a confirmed delete calls the `OpenPhoto` rule, that the Sign Out
  menu item and the sidebar call `closeUnlessItAsks`, and that the sync timer runs.
- `DetailViewerKeyTests.plusAndMinusZoomThePhotoOnScreen` failed once in about ten full runs,
  before b423d69 fixed the focus of the viewer. Not seen since.

## Release 1.1.0: MAC-19 and the grid focus

- MAC-19 is in 1b4b53b. Not tested: the notice on the sign in screen as drawn, the line in the app file that tells Quit about kept editors, and that the Sign Out menu and the sidebar call `closeUnlessItAsks` (the function itself is tested). The empty setter of the editor sheet is a precaution: no test fails without it.
- After the viewer closes, the grid takes the keys back, but not from a text that is being edited. The test opens the viewer in the hosted library view and was seen failing without the check.
- Two full runs stood still at load 45 to 57 in `PhotoEditorSourceLoadTests`, in two different tests that show an editor window. Neither copy had c2fd140 yet, which stops a drag test from opening a real alert and makes `waitUntil` stop at once. Two full runs with it passed.
