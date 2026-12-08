// SQLite, for the SDK runtime's event store (CROW-1619). macOS ships the
// header in its SDK; on Linux it comes from libsqlite3-dev (the swift:6.1
// image ships only the runtime library, so CI installs the headers). Both
// link the system library, the way CZlib links zlib in CrowCore.
#include <sqlite3.h>
