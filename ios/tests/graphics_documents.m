/* Export only synthetic test reports to the app's own Documents folder. */
#import <Foundation/Foundation.h>
#include <stdio.h>
int ios_graphics_documents(char *out, size_t capacity) {
    @autoreleasepool {
        NSURL *documents = [[[NSFileManager defaultManager]
            URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] firstObject];
        if (!documents) return 0;
        NSString *path = [[documents URLByAppendingPathComponent:@"GraphicsTest" isDirectory:YES] path];
        if (![[NSFileManager defaultManager] createDirectoryAtPath:path
             withIntermediateDirectories:YES attributes:nil error:NULL]) return 0;
        const char *bytes = [path fileSystemRepresentation];
        if (!bytes) return 0;
        int n = snprintf(out, capacity, "%s", bytes);
        return n >= 0 && (size_t)n < capacity;
    }
}
