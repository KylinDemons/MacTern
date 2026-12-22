// The pinned sysroot ships these libraries as frameworks without their C headers.
typedef struct _PhodavServer PhodavServer;
typedef struct _SoupServerMessage SoupServerMessage;
typedef struct _SoupMessageHeaders SoupMessageHeaders;
typedef void (*MacTernSoupHandler)(SoupServer *, SoupServerMessage *, const char *, GHashTable *, gpointer);

extern SoupServer *phodav_server_get_soup_server(PhodavServer *);
extern void soup_server_add_early_handler(SoupServer *, const char *, MacTernSoupHandler, gpointer, GDestroyNotify);
extern const char *soup_server_message_get_method(SoupServerMessage *);
extern SoupMessageHeaders *soup_server_message_get_request_headers(SoupServerMessage *);
extern const char *soup_message_headers_get_one(SoupMessageHeaders *, const char *);
extern void soup_server_message_set_status(SoupServerMessage *, guint, const char *);

static const char macTernShareRootKey[] = "mac-tern-share-root";

static void macTernCheckDAVRequest(SoupServer *server, SoupServerMessage *message, const char *path,
                                  GHashTable *query, gpointer data)
{
    const char *root = g_object_get_data(G_OBJECT(server), macTernShareRootKey);
    const char *method = soup_server_message_get_method(message);
    if (!root) {
        soup_server_message_set_status(message, 403, NULL);
        return;
    }
    if (g_strcmp0(method, "OPTIONS") == 0) {
        return;
    }
    if (g_strcmp0(method, "PROPFIND") == 0) {
        const char *depth = soup_message_headers_get_one(soup_server_message_get_request_headers(message), "Depth");
        if (g_strcmp0(depth, "0") != 0 && g_strcmp0(depth, "1") != 0) {
            soup_server_message_set_status(message, 403, NULL);
            return;
        }
    } else if (g_strcmp0(method, "GET") != 0 && g_strcmp0(method, "HEAD") != 0) {
        soup_server_message_set_status(message, 405, NULL);
        return;
    }
    if (!path || path[0] != '/') {
        soup_server_message_set_status(message, 404, NULL);
        return;
    }

    // Check the same decoded path served by Phodav. Keep resolution within the
    // selected directory and reject paths redirected through symbolic links.
    g_autofree gchar *requested = g_canonicalize_filename(path + 1, root);
    g_autofree gchar *prefix = g_strconcat(root, "/", NULL);
    if (!g_str_equal(requested, root) && !g_str_has_prefix(requested, prefix)) {
        soup_server_message_set_status(message, 404, NULL);
        return;
    }
    char resolved[PATH_MAX];
    struct stat info;
    if (!realpath(requested, resolved) || !g_str_equal(requested, resolved)
        || lstat(resolved, &info) != 0 || (!S_ISREG(info.st_mode) && !S_ISDIR(info.st_mode))) {
        soup_server_message_set_status(message, 404, NULL);
    }
}

- (void)setSharedFolderURL:(NSURL *)folder completion:(void (^)(BOOL))completion {
    [CSMain.sharedInstance asyncWith:^{
        SoupServer *server = self.fileSharingServer;
        const char *path = folder.fileSystemRepresentation;
        char resolved[PATH_MAX];
        struct stat info;
        if (!server || (folder && (!path || !realpath(path, resolved)
                                   || strcmp(resolved, "/") == 0
                                   || lstat(resolved, &info) != 0 || !S_ISDIR(info.st_mode)))) {
            if (completion) completion(NO);
            return;
        }
        g_object_set(self.spiceSession, "shared-dir", folder ? resolved : NULL, NULL);
        g_object_set_data_full(G_OBJECT(server), macTernShareRootKey, folder ? g_strdup(resolved) : NULL, g_free);
        if (completion) completion(YES);
    }];
}

static void macTernFileCopyComplete(GObject *source, GAsyncResult *result, gpointer userData)
{
    void (^completion)(NSString *, BOOL) = (__bridge_transfer id)userData;
    GError *error = NULL;
    gboolean success = spice_main_channel_file_copy_finish(SPICE_MAIN_CHANNEL(source), result, &error);
    BOOL cancelled = g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED);
    NSString *message = error ? [NSString stringWithUTF8String:error->message] : nil;
    completion(success ? nil : (message ?: @""), cancelled);
    g_clear_error(&error);
}

- (void)sendFiles:(NSArray<NSURL *> *)files completion:(void (^)(NSString *, BOOL))completion {
    [CSMain.sharedInstance asyncWith:^{
        if (!self.spiceMain || self.fileCopy || files.count == 0) {
            completion(@"", NO);
            return;
        }
        GFile **sources = g_new0(GFile *, files.count + 1);
        for (NSUInteger index = 0; index < files.count; ++index) {
            sources[index] = g_file_new_for_path(files[index].fileSystemRepresentation);
        }
        self.fileCopy = g_cancellable_new();
        void (^finished)(NSString *, BOOL) = ^(NSString *error, BOOL cancelled) {
            GCancellable *copy = self.fileCopy;
            self.fileCopy = NULL;
            cancelled = cancelled || g_cancellable_is_cancelled(copy);
            g_object_unref(copy);
            completion(error, cancelled);
        };
        spice_main_channel_file_copy_async(self.spiceMain, sources, G_FILE_COPY_NONE, self.fileCopy,
                                            NULL, NULL, macTernFileCopyComplete, (__bridge_retained void *)finished);
        for (NSUInteger index = 0; index < files.count; ++index) {
            g_object_unref(sources[index]);
        }
        g_free(sources);
    }];
}

- (void)cancelFileCopy {
    [CSMain.sharedInstance asyncWith:^{
        if (self.fileCopy) g_cancellable_cancel(self.fileCopy);
    }];
}
