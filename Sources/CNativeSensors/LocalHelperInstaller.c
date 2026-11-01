#include "CNativeSensors.h"
#include <Security/Security.h>
#include <ServiceManagement/ServiceManagement.h>
#include <stdio.h>

// Compatibility boundary for a locally signed, unnotarized private build.
// No command runs with an admin shell.
// SMJobBless validates the client's and helper's mutual code requirements.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
bool mc_install_local_helper(char *error, int capacity) {
    AuthorizationRef authorization = NULL;
    AuthorizationItem item = {kSMRightBlessPrivilegedHelper, 0, NULL, 0};
    AuthorizationRights rights = {1, &item};
    AuthorizationFlags flags = kAuthorizationFlagDefaults | kAuthorizationFlagInteractionAllowed | kAuthorizationFlagPreAuthorize | kAuthorizationFlagExtendRights;
    OSStatus status = AuthorizationCreate(&rights, kAuthorizationEmptyEnvironment, flags, &authorization);
    if (status != errAuthorizationSuccess) { snprintf(error, (size_t)capacity, "管理员授权未完成（%d）。", (int)status); return false; }
    CFErrorRef failure = NULL;
    bool ok = SMJobBless(kSMDomainSystemLaunchd, CFSTR("com.sean.MiniCare.privileged"), authorization, &failure);
    AuthorizationFree(authorization, kAuthorizationFlagDefaults);
    if (!ok) {
        if (failure) {
            CFStringRef description = CFErrorCopyDescription(failure);
            if (!CFStringGetCString(description, error, capacity, kCFStringEncodingUTF8)) snprintf(error, (size_t)capacity, "权限助手安装失败。");
            CFRelease(description); CFRelease(failure);
        } else snprintf(error, (size_t)capacity, "权限助手安装失败。");
    }
    return ok;
}
#pragma clang diagnostic pop
