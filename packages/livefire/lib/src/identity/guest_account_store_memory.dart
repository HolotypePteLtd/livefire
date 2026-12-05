import 'guest_account_store.dart';

/// VM default: memory (the caller supplies durable storage).
GuestAccountStore defaultGuestAccountStore() => MemoryGuestAccountStore();
