/// Native (dart:io) extras for the Livefire player SDK. Import this barrel
/// only from non-web code; browsers get the default web store.
///
/// - [FileGuestAccountStore] — durable guest-account storage as a file in
///   the app's documents/support directory (the identity's `GuestAccountStore`
///   for desktop and mobile).
library;

export 'src/identity/guest_account_store.dart'
    show GuestAccountStore, GuestDeviceAccount;
export 'src/identity/guest_account_store_file.dart';
