/// Platform-selected default guest account storage: the browser store
/// on web JS/Wasm, memory on the VM.
library;

export 'guest_account_store.dart'
    show GuestAccountStore, MemoryGuestAccountStore, GuestDeviceAccount;
export 'guest_account_store_memory.dart'
    if (dart.library.js_interop) 'guest_account_store_web.dart';
