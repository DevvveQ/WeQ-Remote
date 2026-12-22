extern char *WeQEmbeddedAPI(int);
extern void WeQCloseEmbeddedAPI(int);
extern int WeQEnsureEmbeddedAPI(int);

extern int WeQOpenGateway(const char *, const char *, const char *, const char *);
extern char *WeQGatewayOrigin(int);
extern int WeQGatewayHasRelease(int);
extern int WeQReloadGateway(int);
extern int WeQHasCachedWebRelease(const char *, const char *);
extern int WeQAttachGateway(int, int, const char *, const char *, const char *, int);
extern void WeQSetGatewayRelease(int, const char *);
extern int WeQEnsureGateway(int);
extern int WeQStoreGatewayImage(int, const char *, const char *, const unsigned char *, int);
extern void WeQCloseGateway(int);
extern void WeQClearComputerCache(const char *, const char *);
