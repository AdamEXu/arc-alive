#import "ka.h"

void KAUpdateDecideUIMode(void) {}
void KAInstallUpdateGate(void) {}
void KAInstallArgs(void) {}
void KAInstallNet(void) {}
void KAInstallEngineLoader(void) {}
void KAInstallCloudKit(void) {}
void KAInstallAuth(void) {}
void KAInstallAccountControls(void) {}
void KAInstallFirestore(void) {}
void KAInstallFlags(void) {}
void KAInstallDefaults(void) {}
void KAInstallUpdates(void) {}
void KAInstallBundleHygiene(void) {}
void KAInstallImportCleanup(void) {}
void KAInstallVersionLine(void) {}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSDictionary *config = KAConfig();
        NSMutableDictionary *report = [NSMutableDictionary dictionary];
        for (int i = 1; i < argc; i++) {
            NSString *path = @(argv[i]);
            id value = KAConfigValue(path);
            report[path] = value ?: [NSNull null];
        }
        report[@"_keys"] = [config.allKeys sortedArrayUsingSelector:@selector(compare:)];
        NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:nil];
        fwrite(json.bytes, 1, json.length, stdout);
        fputc('\n', stdout);
    }
    return 0;
}
