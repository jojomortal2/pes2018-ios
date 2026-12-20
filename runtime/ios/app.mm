// The iOS app: what the Kotlin app and jni.cpp are on Android.
//
// UIKit owns the main thread, so -- as on Android -- the game runs on a thread
// of its own with a large stack (the recompiled PowerPC nests deeply on the host
// stack), and talks to the app only through the android:: seam:
//
//   the view      a CAMetalLayer, handed to the presenter (window.cpp)
//   the pads      GCController, polled every display frame into input.cpp
//   the touches   the on-screen controls (touch.mm)
//   the files     Documents/Game, visible in Files as On My iPhone/PES2018/Game
//
// There is no installer screen: the extracted disc (default.xex, every .cpk,
// nxeart) is copied into Documents/Game with the Files app, and the app starts
// the game once default.xex is there.
#if defined(PES17_ANDROID) && defined(PES17_IOS)
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <GameController/GameController.h>
#import <WebKit/WebKit.h>

#include "../android/android.h"
#include "../gpu/gpu.h"
#include "../apu/audio.h"
#include "../gpu/vulkan/renderer.h"
#include "../install/install.h"
#include "../../launcher/disc.h"
#include "../install/crypto.h"
#include "../install/patches.h"
#include "../log.h"
#include "../run.h"
#include "ios.h"
#include "finder.h"
#include "l10n.h"
#import "touch.h"
#import "download.h"
#import "remote_image.h"
#import "license.h"

#include <filesystem>
#include <pthread.h>
#include <unistd.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <mach/task_info.h>
#include <mach/vm_statistics.h>
#include <sys/stat.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <functional>
#include <fstream>
#include <mutex>
#include <string>
#include <thread>

namespace android::detail { std::string LogTail(); }

// ---- what jni.cpp holds on Android ------------------------------------------
namespace
{
    android::Paths g_paths;
    std::mutex g_statsLock;
    android::Stats g_stats;
    std::atomic<bool> g_started{ false };
    std::string g_gameFolder;
    std::string g_downloadsFolder;
    std::string g_modsFolder;
    std::string g_logsFolder;

    // iOS thermal state is forwarded to the renderer's existing live dynamic-scale
    // controller. Values follow Android's 0..6 thermal-status scale:
    // nominal=0, fair=1, serious=3, critical=4.
    id g_thermalObserver = nil;

    void UpdateThermalStatus()
    {
        const NSProcessInfoThermalState state = NSProcessInfo.processInfo.thermalState;
        int status = 0;
        switch (state)
        {
            case NSProcessInfoThermalStateFair:     status = 1; break;
            case NSProcessInfoThermalStateSerious:  status = 3; break;
            case NSProcessInfoThermalStateCritical: status = 4; break;
            case NSProcessInfoThermalStateNominal:
            default:                                status = 0; break;
        }
        // A disabled protection mode must not trigger thermal scaling.
        if ([NSUserDefaults.standardUserDefaults boolForKey:@"thermal_protection"])
            vk::renderer::SetThermalStatus(status);
        else
            vk::renderer::SetThermalStatus(0);
    }

    void ObserveThermalState()
    {
        UpdateThermalStatus();
        if (g_thermalObserver) return;
        g_thermalObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                        object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification*) { UpdateThermalStatus(); }];
    }

    // ---- installing from a disc image on the phone ---------------------------
    // The port's own installer (install::InstallFrom, the Android app's) reads
    // an Xbox 360 .iso directly and copies only what the game uses -- default.xex,
    // the .cpk archives and nxeart -- checking default.xex against the one this
    // build was made from. The source image is removed after a successful install.
    std::atomic<bool> g_installing{ false };
    std::atomic<bool> g_installFailed{ false };
    std::atomic<bool> g_importingDisc{ false };
    // Prefer the exact disc image the player just selected over older imports.
    std::string g_selectedDiscImage;
    std::mutex g_installLock;
    std::string g_installText;
    // Unpacking CON-wrapped patch archives (a few hundred MB each) runs off the
    // main thread; the game must not start until it finishes, or it would read a
    // container as a .cpk and hang on the loading screen.
    std::atomic<bool> g_repairingPatches{ false };
    std::mutex g_repairLock;
    std::string g_repairText;

    bool RemoveInstalledDiscImage(const std::string& image)
    {
        if (image.empty()) return false;
        NSString* path = [NSString stringWithUTF8String:image.c_str()];
        NSError* error = nil;
        if (![NSFileManager.defaultManager removeItemAtPath:path error:&error])
        {
            LOGW("ios: install succeeded but source ISO cleanup failed: %s (%s)",
                 image.c_str(), error.localizedDescription.UTF8String ?: "unknown error");
            return false;
        }
        LOGI("ios: installed successfully; source ISO removed: %s", image.c_str());
        return true;
    }

    void InstallReport(const char* file, uint64_t done, uint64_t total, void*)
    {
        char text[512];
        // Bytes a second over the last few seconds, for installs from the
        // network where this is the download speed.
        static double lastTime = 0, speed = 0;
        static uint64_t lastDone = 0;
        const double now = CACurrentMediaTime();
        if (done < lastDone || lastTime == 0) { lastDone = done; lastTime = now; speed = 0; }
        else if (now - lastTime >= 1.0)
        {
            const double sample = double(done - lastDone) / (now - lastTime);
            speed = speed > 0 ? 0.7 * speed + 0.3 * sample : sample;
            lastDone = done; lastTime = now;
        }
        if (total)
        {
            // "ไฟล์ 3/41 · dt34_x36.cpk · 42.1% · 3.10/7.36 GB · 12.3 MB/s"
            char rate[48] = "";
            if (speed > 0) std::snprintf(rate, sizeof rate, " · %.1f MB/s", speed / 1e6);
            std::snprintf(text, sizeof text, "%s · %.1f%% · %.2f/%.2f GB%s",
                          file && file[0] ? file : "Instalando",
                          100.0 * double(done) / double(total),
                          double(done) / 1e9, double(total) / 1e9, rate);
        }
        else
            std::snprintf(text, sizeof text, "⏳ %s", file && file[0] ? file : "Preparando instalação");
        {
            std::lock_guard lock(g_installLock);
            g_installText = text;
        }
        // InstallFrom runs on a worker thread. Publish each callback on the
        // main queue so the launcher can update its visible status/progress bar.
        const double fraction = total
            ? std::max(0.0, std::min(1.0, double(done) / double(total))) : -1.0;
        NSString *message = [NSString stringWithUTF8String:text] ?: @"Instalando arquivo ISO…";
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"PESInstallProgressDidChange"
                object:nil userInfo:@{@"text": message, @"fraction": @(fraction)}];
        });
    }

    // Prefer the explicitly selected image, then the newest launcher download.
    // If no launcher download exists, use the newest manually imported ISO/XISO.
    // Directory enumeration order is unspecified, so never return the first match.
    std::string FindDiscImage()
    {
        if (!g_selectedDiscImage.empty() && access(g_selectedDiscImage.c_str(), F_OK) == 0)
            return g_selectedDiscImage;

        NSFileManager* fm = NSFileManager.defaultManager;
        NSString* bestPath = nil;
        NSDate* bestDate = nil;
        BOOL bestIsLauncherDownload = NO;
        for (const std::string& folder : { g_downloadsFolder, g_paths.external, g_gameFolder })
        {
            NSString* folderPath = [NSString stringWithUTF8String:folder.c_str()];
            NSArray<NSString*>* names = [fm contentsOfDirectoryAtPath:folderPath error:nil];
            for (NSString* name in names)
            {
                NSString* lower = name.lowercaseString;
                NSString* candidate = [folderPath stringByAppendingPathComponent:name];
                std::vector<std::filesystem::path> pieces;
                const bool splitImage = install::SplitImageParts(
                    std::filesystem::path(candidate.fileSystemRepresentation), pieces);
                if (![lower hasSuffix:@".iso"] && ![lower hasSuffix:@".xiso"] && !splitImage)
                    continue;

                NSDictionary* attributes = [fm attributesOfItemAtPath:candidate error:nil];
                if (![attributes[NSFileType] isEqualToString:NSFileTypeRegular])
                    continue;
                NSDate* modified = attributes[NSFileModificationDate] ?: [NSDate dateWithTimeIntervalSince1970:0];
                BOOL isLauncherDownload = [name hasPrefix:@"PES2018-"] && [lower hasSuffix:@".iso"];
                if (!bestPath ||
                    (isLauncherDownload && !bestIsLauncherDownload) ||
                    (isLauncherDownload == bestIsLauncherDownload && [modified compare:bestDate] == NSOrderedDescending))
                {
                    bestPath = candidate;
                    bestDate = modified;
                    bestIsLauncherDownload = isLauncherDownload;
                }
            }
        }
        return bestPath ? std::string(bestPath.fileSystemRepresentation) : std::string();
    }

    // An XEX alone is not an installed game. The launcher must not offer
    // PLAY until at least one non-empty CPK archive is present as well.
    bool IsGameInstalled()
    {
        // A previous install may have stopped halfway through. The installer
        // leaves this guard until all XEX/CPK files have been committed.
        const std::string guard = g_gameFolder + "/.installing";
        if (access(guard.c_str(), F_OK) == 0 && !g_installing.load())
        {
            // An install from a link that stopped keeps its guard and its
            // .part files, to resume. If the player then copied the files in
            // with the Files app, each .part has a finished file beside it:
            // drop those leftovers, and once none is left the guard goes too
            // (the checks below still need a good XEX and a CPK).
            namespace fs = std::filesystem;
            std::error_code ec;
            int dropped = 0, left = 0;
            for (const auto& entry : fs::recursive_directory_iterator(g_gameFolder, ec))
            {
                const fs::path part = entry.path();
                if (part.extension() != ".part" || !entry.is_regular_file(ec)) continue;
                fs::path done = part;
                done.replace_extension();
                std::error_code sizeError;
                if (fs::is_regular_file(done, sizeError) && fs::file_size(done, sizeError) > 0 && !sizeError)
                {
                    if (fs::remove(part, sizeError)) dropped++;
                }
                else
                    left++;
            }
            if (!ec && left == 0)
            {
                std::error_code removeError;
                fs::remove(guard, removeError);
                LOGI("install: an install that stopped was finished by hand (%d leftover .part file(s) removed); "
                     "the folder is checked as a whole game now", dropped);
            }
            else
                LOGI("install: an install that stopped is unfinished (%d file(s) still partly downloaded)", left);
        }
        if (access(guard.c_str(), F_OK) == 0) return false;

        const std::string xex = g_gameFolder + "/default.xex";
        struct stat info{};
        if (stat(xex.c_str(), &info) != 0 || !S_ISREG(info.st_mode) || info.st_size <= 0)
            return false;

        // A stale or mismatched executable must not make the launcher report
        // "ready": the runtime will reject it later, after the player taps Play.
        std::ifstream executable(xex, std::ios::binary);
        if (!executable) return false;
        install::crypto::Sha256 digest;
        char buffer[64 << 10];
        while (executable)
        {
            executable.read(buffer, sizeof(buffer));
            const std::streamsize count = executable.gcount();
            if (count > 0) digest.Update(buffer, size_t(count));
        }
        if (!executable.eof() || digest.FinalHex() != PES17_XEX_SHA256_SP)
            return false;

        // CPK archives may live in nested folders on extracted disc images.
        // Enumerate recursively, but never follow symlinks or accept directories.
        NSString* folder = [NSString stringWithUTF8String:g_gameFolder.c_str()];
        NSDirectoryEnumerator<NSURL*>* enumerator =
            [NSFileManager.defaultManager enumeratorAtURL:[NSURL fileURLWithPath:folder isDirectory:YES]
                               includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey, NSURLFileSizeKey]
                                                  options:0
                                             errorHandler:^BOOL(NSURL*, NSError*) { return YES; }];
        for (NSURL* url in enumerator)
        {
            NSNumber* isRegular = nil;
            NSNumber* isSymlink = nil;
            NSNumber* fileSize = nil;
            if (![url getResourceValue:&isRegular forKey:NSURLIsRegularFileKey error:nil] ||
                ![url getResourceValue:&isSymlink forKey:NSURLIsSymbolicLinkKey error:nil] ||
                ![url getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil])
                continue;
            if (isSymlink.boolValue || !isRegular.boolValue || fileSize.unsignedLongLongValue == 0)
                continue;
            if ([url.lastPathComponent.lowercaseString hasSuffix:@".cpk"])
                return true;
        }
        return false;
    }

    void* GameThread(void*)
    {
        android::perf::PinToBigCores();
        const std::string image = g_gameFolder + "/default.xex";
        char imageArg[1024], rootArg[1024], program[] = "pes17";
        std::snprintf(imageArg, sizeof imageArg, "%s", image.c_str());
        std::snprintf(rootArg, sizeof rootArg, "%s", g_gameFolder.c_str());
        char* argv[] = { program, imageArg, rootArg, nullptr };
        LOGI("ios: starting the game from %s", imageArg);
        const int result = pes17::Run(3, argv);
        LOGI("ios: the run ended with %d", result);
        ios::detail::SetRunning(false);
        g_started.store(false);
        return nullptr;
    }

    bool StartGameThread()
    {
        pthread_attr_t attributes;
        pthread_attr_init(&attributes);
        // 64 MB of address space, backed only as the stack grows (jni.cpp).
        pthread_attr_setstacksize(&attributes, 64u << 20);
        pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
        pthread_t thread{};
        const int error = pthread_create(&thread, &attributes, &GameThread, nullptr);
        pthread_attr_destroy(&attributes);
        if (error != 0) LOGE("ios: the game thread would not start (%d)", error);
        return error == 0;
    }

    std::string Folder(NSSearchPathDirectory which)
    {
        NSArray<NSString*>* found = NSSearchPathForDirectoriesInDomains(which, NSUserDomainMask, YES);
        return found.count ? std::string(found.firstObject.UTF8String) : std::string();
    }

    void MakeFolder(const std::string& path)
    {
        [[NSFileManager defaultManager] createDirectoryAtPath:[NSString stringWithUTF8String:path.c_str()]
                                  withIntermediateDirectories:YES attributes:nil error:nil];
    }

    // Never delete an existing disc image or MOD before a replacement has
    // been copied successfully. Keep both imports by choosing a free filename.
    NSString* UniqueImportDestination(NSString* folder, NSString* filename)
    {
        NSFileManager* fm = NSFileManager.defaultManager;
        NSString* candidate = [folder stringByAppendingPathComponent:filename];
        if (![fm fileExistsAtPath:candidate]) return candidate;
        NSString* stem = filename.stringByDeletingPathExtension;
        NSString* ext = filename.pathExtension;
        for (NSUInteger n = 2; n < NSUIntegerMax; ++n)
        {
            NSString* numbered = ext.length
                ? [NSString stringWithFormat:@"%@-%lu.%@", stem, (unsigned long)n, ext]
                : [NSString stringWithFormat:@"%@-%lu", filename, (unsigned long)n];
            candidate = [folder stringByAppendingPathComponent:numbered];
            if (![fm fileExistsAtPath:candidate]) return candidate;
        }
        return [folder stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@-%@", NSUUID.UUID.UUIDString, filename]];
    }

    // What the inbox is for, where a player looking at it in Files will see it.
    void WriteInboxReadme(const std::string& inbox)
    {
        MakeFolder(inbox);
        const std::string path = inbox + "/README.txt";
        if (access(path.c_str(), F_OK) == 0) return;
        if (FILE* f = std::fopen(path.c_str(), "w"))
        {
            std::fputs(
                "Coloque os arquivos de patch nesta pasta (PES2018/Inbox), feche o jogo completamente e abra novamente.\n"
                "Os patches devem ser exclusivamente da versão Xbox 360.\n"
                "Drop patch files in this folder (PES2018/Inbox), then close the game fully\n"
                "and open it again. Patches must be for the Xbox 360 version.\n\n"
                "* An Xbox 360 save package (CON/LIVE/PIRS file), e.g. an edit / option file with\n"
                "  player names, teams and kits: unpacked into saves/<its name>/.\n"
                "  Keep the package's original file name - it is the name the game looks for.\n"
                "  A save already there under that name is kept as saves/<name>.bak.\n"
                "* Any other file, e.g. dt80_x36.cpk: moved to PES2018/Mods and read instead of\n"
                "  the disc's file with the same name.\n"
                "* A folder: its contents are merged into PES2018/Mods, keeping their paths.\n"
                "* A .zip: unpacked and its files merged into PES2018/Mods (a single wrapper\n"
                "  folder inside is stepped into automatically).\n\n"
                "You can also organise mods yourself: make your own folders inside PES2018/Mods\n"
                "(e.g. a folder per mod) and put the .cpk files inside. The game reads one level\n"
                "of folders, so keep each file name unique across folders.\n\n"
                "What was imported is listed in imported.txt; the originals go to done/.\n"
                "To undo a mod, delete it from PES2018/Mods.\n", f);
            std::fclose(f);
        }
    }

    // ---- the Settings app page (cmake/ios/Settings.bundle) -------------------
    // Read once as the app starts, into the PES17_ switches the runtime reads.
    // Set without overwriting, before perf.cpp's defaults (which also do not
    // overwrite) -- and Documents/env_override, which does overwrite, still
    // has the last word for testing.
    void ApplyUserSettings()
    {
        NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
        // Clear optional switches so repeated launcher edits cannot leave stale runtime values.
        const char* optionalKeys[] = { "PES17_UPSCALER", "PES17_SCALE", "PES17_FPS_LIMIT",
                                         "PES17_DYNAMIC_SCALE", "PES17_HEAT_SCALE", "PES17_LOAD_SCALE", "PES17_SCENE_SCALE", "PES17_NO_CROWD",
                                         "PES17_NO_MSAA", "PES17_MSAA", "PES17_BC_ASTC",
                                         "PES17_TEXTURE_STORE", "PES17_TEXTURE_STORE_MB", "PES17_ASPECT", "PES17_FRAMEGEN" };
        for (const char* key : optionalKeys) unsetenv(key);
        // Settings.bundle's DefaultValues only reach NSUserDefaults once the
        // page has been opened, so the same defaults are registered here.
        // One-time migration: older installs persisted full_pad=NO, which overrides registerDefaults.
        // The Xbox gamepad is now the requested first-launch layout.
        if (![d boolForKey:@"pes17_full_pad_default_v1"]) {
            [d setBool:YES forKey:@"full_pad"];
            [d setBool:YES forKey:@"pes17_full_pad_default_v1"];
        }
        [d registerDefaults:@{ @"resolution": @"native", @"widescreen": @YES, @"framerate": @"60", @"thermal_protection": @YES,
                               @"manual_pass": @NO, @"full_pad": @YES, @"haptics": @YES, @"pad_player2": @NO,
                               @"backups_kept": @"5", @"astc": @YES, @"gesture_ms": @"500", @"swipe_distance": @"medium",
                               @"msaa": @YES, @"aniso": @"16", @"fsr_sharpness": @"0.2", @"colour": @"natural",
                               @"brightness": @"normal", @"ball_size": @"1", @"show_fps": @YES, @"show_ball": @YES, @"fps_top_right": @NO, @"hud_fps_size": @13, @"hud_thermal_thickness": @5,
                               @"hud_scale": @"0.75", @"hud_alpha": @"0.7",
                               @"opacity": @"0.8", @"set_piece_button": @YES, @"pause_on_leave": @YES,
                               @"finder": @NO, @"auto_labels": @YES, @"dynamic_res": @NO, @"crowd": @YES, @"launcher_music": @YES, @"quality_preset": @"medium",
                               @"ring_always": @YES, @"stick_fixed": @NO, @"my_team": @"home", @"button_type": @"type1" }];

        // Individual Settings.bundle controls are authoritative. Do not apply a
        // hidden quality_preset here: Root.plist exposes per-setting controls,
        // and rewriting them at every launch silently discards the player's choices.

        NSString* resolution = [d stringForKey:@"resolution"] ?: @"native";
        // HD (PES17_SCALE=2, 1440p) was dropped: its render targets filled the
        // texture budget and the players and crowd went black. A phone left on
        // it moves to the 1080p scene-scale mode, which is lighter.
        if ([resolution isEqualToString:@"hd"])
        {
            resolution = @"fsr1080";
            [d setObject:resolution forKey:@"resolution"];
        }
        // 1080p is the heaviest mode: it needs the lighter texture format and
        // the load-driven scaler, set further down, to stay stable (see below).
        const bool heavy1080 = [resolution isEqualToString:@"fsr1080"];
        if ([resolution isEqualToString:@"performance"])
            setenv("PES17_SCENE_SCALE", "0.75", 0);
        else if ([resolution isEqualToString:@"sharp"])
        {
            setenv("PES17_SCENE_SCALE", "1", 0);
            setenv("PES17_UPSCALER", "fsr", 0);
        }
        else if (heavy1080)
        {
            // Draw the scene at a real 1920x1080 (1.5x) and let FSR take it the
            // rest of the way to the screen. Between Sharp and HD for heat.
            setenv("PES17_SCENE_SCALE", "1.5", 0);
            setenv("PES17_UPSCALER", "fsr", 0);
            // 1080p is GPU-bound: without a cushion the frame time spikes into
            // stutter, and the 1920x1080 passes plus the full texture set ran a
            // 6 GB A16 out of GPU memory and lost the device (crash). The load
            // scaler lets the scene drop below 1.5x when a frame runs long, so
            // it stays smooth and never pins at the ceiling under pressure.
            setenv("PES17_LOAD_SCALE", "1", 0);
        }
        else
            setenv("PES17_SCENE_SCALE", "1", 0);

        // Widescreen: the cameras see as wide as the screen is (main.cpp, Widen).
        // The whole panel, not the safe area: the picture runs under the
        // corners and the island, as the system's own games do.
        if ([d boolForKey:@"widescreen"])
        {
            const CGRect bounds = UIScreen.mainScreen.nativeBounds;
            const double longSide = std::max(bounds.size.width, bounds.size.height);
            const double shortSide = std::min(bounds.size.width, bounds.size.height);
            if (shortSide > 0)
            {
                char text[32];
                std::snprintf(text, sizeof text, "%.4f", std::min(longSide / shortSide, 3.0));
                setenv("PES17_ASPECT", text, 0);
            }
        }

        // Compressed textures: the disc's BC1-3 textures, which the A16 cannot
        // sample, converted to ASTC 4x4 (which it can) instead of decoded to
        // RGBA8 -- a quarter of the memory -- and the conversions kept on disk
        // so the next session reads them back instead of doing them again
        // (docs/textures.md). The store is capped at 512 MB of the phone.
        // A phone that lets this app have under 3.5 GB (4 GB iPhones such as
        // the iPhone 11) always gets them: RGBA8 textures are what runs such a
        // phone out of memory first, and the setting is easy to miss.
        const uint32_t allowedMB = android::perf::AvailableMemoryMB();
        const bool lowMemory = allowedMB < 3500;
        if (lowMemory && ![d boolForKey:@"astc"])
            LOGI("ios: %u MB allowed; compressed textures on regardless of the setting", allowedMB);

        // Low-RAM profile (4 GB iPhones: 11/12/13, ~2 GB app budget). These phones
        // play a match fine but the system kills the app at full time, when the
        // result/stats screen loads kits and faces on top of the match's own
        // memory (jetsam, no warning first). Lower the baseline so that spike
        // fits: a smaller texture cache and upload arena than the default
        // (budget/6, 192 MB), plus dynamic scene scaling so load drops resolution
        // instead of pushing memory. A16/6 GB+ phones are untouched. perf.cpp sets
        // these with setenv(,0) (no overwrite), so setting them here wins.
        if (lowMemory)
        {
            const uint32_t tightTexMB = std::clamp(allowedMB / 8, 224u, 320u);
            char buf[16];
            std::snprintf(buf, sizeof buf, "%u", tightTexMB);
            setenv("PES17_TEXTURE_BUDGET_MB", buf, 1);
            setenv("PES17_ARENA_MB", "128", 1);
            setenv("PES17_NO_SHADOW", "1", 1);
            setenv("PES17_LOAD_SCALE", "1", 1);
            LOGI("ios: low-RAM profile (%u MB allowed): textures %u MB, arena 128 MB,"
                 " no vertex shadow, dynamic scene scale on", allowedMB, tightTexMB);
        }
        // 1080p decoded to RGBA8 is four times the texture memory of ASTC, and
        // that is what tipped a 6 GB A16 into repeated iOS memory warnings: the
        // budget was cut to a quarter, textures thrashed (evicted ~600 MB a
        // pass), and the churn ended in a GPU page fault that lost the device.
        // ASTC (near-lossless) keeps 1080p inside the budget, so force it there
        // whatever the setting, the same way the low-RAM path does.
        if (heavy1080 && !lowMemory && ![d boolForKey:@"astc"])
            LOGI("ios: 1080p mode; compressed textures on regardless of the setting");
        if (lowMemory || heavy1080 || [d boolForKey:@"astc"])
        {
            setenv("PES17_BC_ASTC", "1", 0);
            const std::string files = android::GetPaths().files;
            if (!files.empty())
            {
                setenv("PES17_TEXTURE_STORE", (files + "/texture_store.bin").c_str(), 0);
                setenv("PES17_TEXTURE_STORE_MB", "512", 0);
            }
        }

        // Picture: anti-aliasing (the title's own MSAA, which perf.cpp turns
        // off unless told), texture filtering, FSR's sharpness, colour,
        // brightness and the ball's size.
        // Anti-aliasing: off, the title's own (2x), or 4x. The old on/off switch
        // is read until the new one has been set.
        NSString* aa = [d stringForKey:@"aa_level"] ?: ([d boolForKey:@"msaa"] ? @"on" : @"off");
        setenv("PES17_NO_MSAA", [aa isEqualToString:@"off"] ? "1" : "0", 0);
        if ([aa isEqualToString:@"4"]) setenv("PES17_MSAA", "4", 0);
        // Thermal protection is user-controllable in Settings.bundle.
        // When disabled, do not feed a non-nominal thermal status to the renderer.
        if ([d boolForKey:@"thermal_protection"])
            setenv("PES17_HEAT_SCALE", "1", 0);
        else
            setenv("PES17_HEAT_SCALE", "0", 1);
        // Dynamic resolution is the GPU-time rule only. Keep it independent from
        // thermal protection so the thermal toggle remains authoritative.
        if ([d boolForKey:@"dynamic_res"]) setenv("PES17_LOAD_SCALE", "1", 0);
        // Crowd: off saves the GPU (the stands stay, empty).
        if (![d boolForKey:@"crowd"]) setenv("PES17_NO_CROWD", "1", 0);
        setenv("PES17_MAX_ANISO", ([d stringForKey:@"aniso"] ?: @"16").UTF8String, 0);
        setenv("PES17_FSR_SHARPNESS", ([d stringForKey:@"fsr_sharpness"] ?: @"0.2").UTF8String, 0);
        NSString* colour = [d stringForKey:@"colour"] ?: @"natural";
        setenv("PES17_VIVID", [colour isEqualToString:@"extra"] ? "0.7" : [colour isEqualToString:@"vivid"] ? "0.35" : "0", 0);
        NSString* brightness = [d stringForKey:@"brightness"] ?: @"normal";
        setenv("PES17_GAMMA", [brightness isEqualToString:@"darker"] ? "1.12" : [brightness isEqualToString:@"brighter"] ? "0.88" : "1", 0);
        setenv("PES17_BALL_SCALE", ([d stringForKey:@"ball_size"] ?: @"1").UTF8String, 0);

        // Only expose and honour the two supported frame-rate modes.
        // Repair stale or manually edited preferences instead of silently
        // running uncapped when an unknown value was persisted.
        NSString* rate = [d stringForKey:@"framerate"] ?: @"60";
        // Three modes: 60 native; 30 = the title capped at 30 and shown as
        // drawn (least heat and battery); 30fg = capped at 30 with a generated
        // frame between each pair, shown at 60 Hz. The old 45 becomes 30.
        if ([rate isEqualToString:@"45"])
        {
            rate = @"30";
            [d setObject:rate forKey:@"framerate"];
        }
        if (![rate isEqualToString:@"30"] && ![rate isEqualToString:@"30fg"] && ![rate isEqualToString:@"60"])
        {
            rate = @"60";
            [d setObject:rate forKey:@"framerate"];
        }
        const bool frameGeneration = [rate isEqualToString:@"30fg"];
        if ([rate isEqualToString:@"60"])
            unsetenv("PES17_FPS_LIMIT");
        else
            setenv("PES17_FPS_LIMIT", "30", 1);
        if (frameGeneration)
            setenv("PES17_FRAMEGEN", "1", 1);
        else
            unsetenv("PES17_FRAMEGEN");
        LOGI("ios: frame rate %s, frame generation %s", rate.UTF8String,
             frameGeneration ? "on (30 to 60)" : "off");

        // Thermal load is handled by the renderer's live controller. Do not
        // force a lower scene-scale ceiling or overwrite FPS/MSAA/crowd choices
        // here: those launch-time overrides would remain after the phone cooled
        // and prevent the controller from restoring the player's selected quality.
        const NSProcessInfoThermalState thermal = NSProcessInfo.processInfo.thermalState;
        if ([d boolForKey:@"thermal_protection"] && thermal >= NSProcessInfoThermalStateSerious)
            LOGW("ios: serious thermal state at launch; renderer will lower scene scale and recover after cooling");
        else if ([d boolForKey:@"thermal_protection"] && thermal == NSProcessInfoThermalStateFair)
            LOGI("ios: fair thermal state at launch; monitoring live thermal status");
        LOGI("ios: settings: resolution %s, widescreen %s (aspect %s), frame rate %s, compressed textures %d, "
             "anti-aliasing %s, dynamic resolution %d, crowd %d, filtering %sx, sharpness %s, colour %s, brightness %s, ball %s, "
             "manual pass %d, full pad %d",
             resolution.UTF8String, [d boolForKey:@"widescreen"] ? "on" : "off",
             std::getenv("PES17_ASPECT") ?: "-", rate.UTF8String, int([d boolForKey:@"astc"]),
             aa.UTF8String, int([d boolForKey:@"dynamic_res"]), int([d boolForKey:@"crowd"]),
             std::getenv("PES17_MAX_ANISO") ?: "-",
             std::getenv("PES17_FSR_SHARPNESS") ?: "-", colour.UTF8String, brightness.UTF8String,
             std::getenv("PES17_BALL_SCALE") ?: "-",
             int([d boolForKey:@"manual_pass"]), int([d boolForKey:@"full_pad"]));
    }

    // ---- save backups ------------------------------------------------------------
    // Documents/saves copied to Documents/backups/<date time>/ as the app
    // starts, the newest `backups_kept` kept. Skipped when nothing in saves/
    // changed since the last copy, so opening the app five times does not push
    // a real backup out.
    void BackupSaves(const std::string& saves, const std::string& backups)
    {
        NSFileManager* fm = NSFileManager.defaultManager;
        NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
        const NSInteger keep = [[d stringForKey:@"backups_kept"] integerValue];
        if (keep <= 0) return;
        NSString* from = [NSString stringWithUTF8String:saves.c_str()];
        NSString* root = [NSString stringWithUTF8String:backups.c_str()];

        // What saves/ holds now: every file's path, size and time.
        unsigned long long bytes = 0;
        double newest = 0;
        NSUInteger files = 0;
        NSDirectoryEnumerator* walk = [fm enumeratorAtPath:from];
        for (NSString* name in walk)
        {
            NSDictionary* a = walk.fileAttributes;
            if (![a[NSFileType] isEqual:NSFileTypeRegular]) continue;
            files++;
            bytes += [a[NSFileSize] unsignedLongLongValue];
            newest = std::max(newest, [a[NSFileModificationDate] timeIntervalSince1970]);
        }
        if (!files) return;
        NSString* print = [NSString stringWithFormat:@"%lu:%llu:%.0f", (unsigned long)files, bytes, newest];
        if ([[d stringForKey:@"last_backup_print"] isEqualToString:print]) return;

        [fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
        NSDateFormatter* f = [NSDateFormatter new];
        f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        f.dateFormat = @"yyyy-MM-dd HH.mm.ss";
        NSString* to = [root stringByAppendingPathComponent:[f stringFromDate:NSDate.date]];
        NSError* error = nil;
        // copyItemAtPath makes the copy, not the folders above it.
        if (![fm createDirectoryAtPath:to withIntermediateDirectories:YES attributes:nil error:&error] ||
            ![fm copyItemAtPath:from toPath:[to stringByAppendingPathComponent:@"saves"] error:&error])
        {
            LOGW("ios: the save backup failed: %s", error.localizedDescription.UTF8String);
            return;
        }
        [d setObject:print forKey:@"last_backup_print"];
        LOGI("ios: saves backed up to %s (%lu files, %llu bytes)", to.UTF8String, (unsigned long)files, bytes);

        // The names sort by date; the oldest beyond `keep` go.
        NSArray<NSString*>* all = [[fm contentsOfDirectoryAtPath:root error:nil]
            sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray<NSString*>* dated = [NSMutableArray array];
        for (NSString* name in all)
            if (name.length == 19 && [name characterAtIndex:4] == '-') [dated addObject:name];
        for (NSInteger i = 0; i + keep < NSInteger(dated.count); i++)
            [fm removeItemAtPath:[root stringByAppendingPathComponent:dated[i]] error:nil];
    }
}

void android::SetPaths(const Paths& paths) { g_paths = paths; }
bool android::Started() { return g_started.load(); }
const android::Paths& android::GetPaths() { return g_paths; }
void android::PublishStats(const Stats& stats)
{
    std::lock_guard lock(g_statsLock);
    g_stats = stats;
}
android::Stats android::GetStats()
{
    std::lock_guard lock(g_statsLock);
    return g_stats;
}

// XamShowKeyboardUI: the system keyboard in an alert, answered on the main thread.
void android::ui::ShowKeyboard(const std::string& title, const std::string& description, const std::string& initial,
                               uint32_t maxChars, std::function<void(bool, const std::string&)> done)
{
    auto callback = std::make_shared<std::function<void(bool, const std::string&)>>(std::move(done));
    NSString* titleText = [NSString stringWithUTF8String:title.c_str()];
    NSString* message = [NSString stringWithUTF8String:description.c_str()];
    NSString* start = [NSString stringWithUTF8String:initial.c_str()];
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:titleText
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField* field) { field.text = start; }];
        [alert addAction:[UIAlertAction actionWithTitle:ios::l10n::Tr(ios::l10n::msg::kCancel) style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction*) { (*callback)(false, ""); }]];
        [alert addAction:[UIAlertAction actionWithTitle:ios::l10n::Tr(ios::l10n::msg::kOK) style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction*) {
            std::string text = alert.textFields.firstObject.text.UTF8String ?: "";
            if (maxChars && text.size() > maxChars) text.resize(maxChars);
            (*callback)(true, text);
        }]];
        UIViewController* top = UIApplication.sharedApplication.delegate.window.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
        if (top) [top presentViewController:alert animated:YES completion:nil];
        else (*callback)(false, "");
    });
}

// ---- the view the game draws into ---------------------------------------------
// The PES 2018 launcher accent colour (#C6FF3D).
static UIColor* PESLime() { return [UIColor colorWithRed:0.776 green:1.0 blue:0.239 alpha:1]; }
// One theme for every page: the launcher's night pitch, glass cards, lime accents.
static UIColor* PESThemeBG() { return [UIColor colorWithRed:0.030 green:0.070 blue:0.052 alpha:1]; }
static UIColor* PESCardBG() { return [UIColor colorWithWhite:1 alpha:0.07]; }
static UIColor* PESCardBorder() { return [PESLime() colorWithAlphaComponent:0.40]; }
static void PESStyleClose(UIButton* b)
{
    b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    b.layer.borderWidth = 1; b.layer.borderColor = [PESLime() colorWithAlphaComponent:0.55].CGColor;
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
}

@interface PESGameView : UIView
@property (nonatomic, assign) BOOL onExternal;   // this view is the TV's, not the phone's
@end

@implementation PESGameView
+ (Class)layerClass { return CAMetalLayer.class; }

- (void)layoutSubviews
{
    [super layoutSubviews];
    UIScreen* screen = self.window ? self.window.screen : UIScreen.mainScreen;
    const CGFloat scale = screen.nativeScale;
    self.contentScaleFactor = scale;
    CAMetalLayer* layer = (CAMetalLayer*)self.layer;
    const CGSize size = CGSizeMake(self.bounds.size.width * scale, self.bounds.size.height * scale);
    if (size.width < 1 || size.height < 1) return;
    layer.drawableSize = size;
    // 60 Hz: the title's pacing is the console's, a frame a 60 Hz blank. The
    // Info.plist no longer opts in to ProMotion's 120 Hz, so the panel runs at
    // 60 for this app; the presenter is told so even where the screen could go
    // higher, and the 30 FPS cap gives the renderer a longer frame budget.
    const double most = double(screen.maximumFramesPerSecond);
    const double hz = most > 0 ? std::min(most, 60.0) : 60.0;
    if (_onExternal)
        ios::detail::SetExternalLayer((__bridge void*)layer, uint32_t(size.width), uint32_t(size.height), hz);
    else
        ios::detail::SetLayer((__bridge void*)layer, uint32_t(size.width), uint32_t(size.height), hz);
}
@end

// The window shown on a connected TV: nothing but the game, at the TV's own
// size. The phone keeps the touch controls and plays the part of the gamepad.
@interface PESExternalViewController : UIViewController
@end

@implementation PESExternalViewController
- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    PESGameView* game = [[PESGameView alloc] initWithFrame:self.view.bounds];
    game.onExternal = YES;
    game.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:game];
}
@end

// In-app download popup. Hosts such as GoFile and Google Drive require JavaScript,
// cookies and user interaction; a WKWebView keeps that flow inside the launcher.
@interface PESDownloadWebViewController : UIViewController <WKNavigationDelegate, WKUIDelegate>
@property(nonatomic, copy) void (^onDirectURL)(NSURL* url, NSDictionary<NSString *, NSString *> *headers);
@property(nonatomic, strong) WKWebView* webView;
@property(nonatomic, strong) UILabel* hintLabel;
@property(nonatomic, copy) NSString* resolvedUserAgent;
@end

@implementation PESDownloadWebViewController
- (void)loadView {
    UIView* root = [UIView new];
    root.backgroundColor = PESThemeBG();
    self.view = root;
    WKWebViewConfiguration* config = [WKWebViewConfiguration new];
    self.webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:config];
    self.webView.navigationDelegate = self;
    self.webView.UIDelegate = self;
    self.webView.translatesAutoresizingMaskIntoConstraints = NO;
    self.webView.backgroundColor = UIColor.blackColor;
    [root addSubview:self.webView];
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"Fechar" forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close addTarget:self action:@selector(closePopup) forControlEvents:UIControlEventTouchUpInside];
    self.hintLabel = [UILabel new];
    self.hintLabel.text = @"Abra a página de download no app e toque no botão Download no site";
    self.hintLabel.textColor = UIColor.whiteColor;
    self.hintLabel.font = [UIFont systemFontOfSize:13];
    self.hintLabel.numberOfLines = 2;
    self.hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:self.hintLabel]; [root addSubview:close];
    [NSLayoutConstraint activateConstraints:@[
        [close.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:8],
        [close.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-16],
        [close.heightAnchor constraintEqualToConstant:40],
        [self.hintLabel.topAnchor constraintEqualToAnchor:close.bottomAnchor constant:4],
        [self.hintLabel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:14],
        [self.hintLabel.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-14],
        [self.hintLabel.heightAnchor constraintGreaterThanOrEqualToConstant:34],
        [self.webView.topAnchor constraintEqualToAnchor:self.hintLabel.bottomAnchor constant:8],
        [self.webView.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [self.webView.bottomAnchor constraintEqualToAnchor:root.bottomAnchor]
    ]];
}
- (void)loadShareURL:(NSURL*)url { [self loadViewIfNeeded]; [self.webView loadRequest:[NSURLRequest requestWithURL:url]]; }
- (void)closePopup { [self dismissViewControllerAnimated:YES completion:nil]; }
- (WKWebView*)webView:(WKWebView*)webView createWebViewWithConfiguration:(WKWebViewConfiguration*)configuration
 forNavigationAction:(WKNavigationAction*)navigationAction windowFeatures:(WKWindowFeatures*)windowFeatures
{
    // GoFile and Google Drive may open the actual download in target=_blank.
    // Keep that navigation inside this popup instead of silently dropping it
    // or handing it to Safari.
    if (!navigationAction.targetFrame || !navigationAction.targetFrame.isMainFrame) {
        LOGI("download page: new window for %s%s", navigationAction.request.URL.host.UTF8String ?: "?",
             navigationAction.request.URL.path.UTF8String ?: "");
        [webView loadRequest:navigationAction.request];
    }
    return nil;
}
- (void)webView:(WKWebView*)webView decidePolicyForNavigationAction:(WKNavigationAction*)navigationAction
 decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    // A link with the HTML download attribute (Pixeldrain's Download button) is
    // dropped by WKWebView unless the delegate takes it as a WKDownload. Load
    // it as an ordinary navigation instead, so the response check below sees
    // the file and hands it to the background download manager.
    if (@available(iOS 14.5, *)) {
        if (navigationAction.shouldPerformDownload) {
            LOGI("download page: download link to %s%s", navigationAction.request.URL.host.UTF8String ?: "?",
                 navigationAction.request.URL.path.UTF8String ?: "");
            decisionHandler(WKNavigationActionPolicyCancel);
            NSMutableURLRequest *request = [navigationAction.request mutableCopy];
            dispatch_async(dispatch_get_main_queue(), ^{ [webView loadRequest:request]; });
            return;
        }
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}
- (void)webView:(WKWebView*)webView decidePolicyForNavigationResponse:(WKNavigationResponse*)navigationResponse decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    NSURLResponse* response = navigationResponse.response;
    NSString* mime = response.MIMEType.lowercaseString ?: @"";
    NSString* path = response.URL.path.lowercaseString ?: @"";
    NSHTTPURLResponse* httpResponse = [response isKindOfClass:NSHTTPURLResponse.class]
        ? (NSHTTPURLResponse*)response : nil;
    BOOL successfulHTTPS = [response.URL.scheme.lowercaseString isEqualToString:@"https"] &&
        response.URL.host.length > 0 && httpResponse &&
        httpResponse.statusCode >= 200 && httpResponse.statusCode < 300;
    LOGI("download page: response %ld %s from %s%s (%s frame, %s)", (long)(httpResponse ? httpResponse.statusCode : 0),
         mime.UTF8String, response.URL.host.UTF8String ?: "?", response.URL.path.UTF8String ?: "",
         navigationResponse.isForMainFrame ? "main" : "sub",
         navigationResponse.canShowMIMEType ? "shown" : "not shown");
    BOOL likelyFile = ![mime containsString:@"html"] &&
        ([path hasSuffix:@".iso"] || [path hasSuffix:@".xiso"] || [path hasSuffix:@".zip"] ||
         [mime containsString:@"octet-stream"] || [mime containsString:@"application/zip"]);
    // Do not hijack HTTP errors, redirects, or non-HTTPS responses as downloads.
    // Let the provider page render its own error/login/challenge response.
    if (successfulHTTPS && (navigationResponse.canShowMIMEType == NO || likelyFile)) {
        NSURL* directURL = response.URL;
        decisionHandler(WKNavigationResponsePolicyCancel);
        if (directURL && self.onDirectURL) {
            self.hintLabel.text = @"Link direto encontrado! Preparando sessão para baixar…";
            [webView.configuration.websiteDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
                NSMutableArray<NSString *> *pairs = [NSMutableArray array];
                NSString *host = directURL.host.lowercaseString ?: @"";
                NSString *requestPath = directURL.path.length ? directURL.path : @"/";
                BOOL isHTTPS = [directURL.scheme.lowercaseString isEqualToString:@"https"];
                NSDate *now = [NSDate date];
                for (NSHTTPCookie *cookie in cookies) {
                    NSString *domain = cookie.domain.lowercaseString;
                    while ([domain hasPrefix:@"."]) domain = [domain substringFromIndex:1];
                    BOOL domainMatches = domain.length && ([host isEqualToString:domain] ||
                        [host hasSuffix:[@"." stringByAppendingString:domain]]);
                    NSString *cookiePath = cookie.path.length ? cookie.path : @"/";
                    BOOL pathMatches = [requestPath hasPrefix:cookiePath] &&
                        ((requestPath.length == cookiePath.length) ||
                         [cookiePath hasSuffix:@"/"] ||
                         [requestPath characterAtIndex:cookiePath.length] == '/');
                    BOOL notExpired = !cookie.expiresDate || [cookie.expiresDate compare:now] == NSOrderedDescending;
                    if (domainMatches && pathMatches && notExpired && (!cookie.isSecure || isHTTPS))
                        [pairs addObject:[NSString stringWithFormat:@"%@=%@", cookie.name, cookie.value]];
                }
                NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
                if (pairs.count) headers[@"Cookie"] = [pairs componentsJoinedByString:@"; "];
                // Referer is the page that initiated the download, not the file URL itself.
                if (webView.URL.absoluteString.length) headers[@"Referer"] = webView.URL.absoluteString;
                NSString *userAgent = self.resolvedUserAgent ?: webView.customUserAgent;
                if (userAgent.length) headers[@"User-Agent"] = userAgent;
                dispatch_async(dispatch_get_main_queue(), ^{
                    self.onDirectURL(directURL, headers);
                    [self dismissViewControllerAnimated:YES completion:nil];
                });
            }];
        } else {
            self.hintLabel.text = @"O site enviou um arquivo não suportado. Tente clicar em Download novamente";
        }
        return;
    }
    decisionHandler(WKNavigationResponsePolicyAllow);
}
- (void)webView:(WKWebView*)webView didStartProvisionalNavigation:(WKNavigation*)navigation {
    self.hintLabel.text = @"Abrindo página de download...";
}
- (void)webView:(WKWebView*)webView didFinishNavigation:(WKNavigation*)navigation {
    self.hintLabel.text = @"Toque no botão Download no site para iniciar. Se houver verificação, conclua nesta tela";
    // NSURLSession does not inherit WKWebView's default Safari user agent.
    // Capture it after the provider page loads so browser-gated CDNs receive
    // the same UA as the in-app page that initiated the download.
    [webView evaluateJavaScript:@"navigator.userAgent" completionHandler:^(id result, NSError *error) {
        if ([result isKindOfClass:NSString.class] && [result length] > 0)
            self.resolvedUserAgent = (NSString *)result;
    }];
}
- (void)webView:(WKWebView*)webView didFailProvisionalNavigation:(WKNavigation*)navigation withError:(NSError*)error {
    LOGW("download page: load failed: %s %ld: %s", error.domain.UTF8String, (long)error.code,
         error.localizedDescription.UTF8String ?: "");
    if (error.code == NSURLErrorCancelled) return;
    self.hintLabel.text = [NSString stringWithFormat:@"Falha ao abrir página: %@ · Verifique sua internet e tente novamente", error.localizedDescription ?: @"Erro de rede"];
}
- (void)webView:(WKWebView*)webView didFailNavigation:(WKNavigation*)navigation withError:(NSError*)error {
    LOGW("download page: load failed: %s %ld: %s", error.domain.UTF8String, (long)error.code,
         error.localizedDescription.UTF8String ?: "");
    if (error.code == NSURLErrorCancelled) return;
    self.hintLabel.text = [NSString stringWithFormat:@"Falha ao carregar página: %@", error.localizedDescription ?: @"Erro de rede"];
}
- (void)webViewWebContentProcessDidTerminate:(WKWebView*)webView {
    self.hintLabel.text = @"A página parou de responder. Recarregando…";
    [webView reload];
}
@end

// In-game performance HUD: frame rate, frame time, app memory, available RAM and iOS thermal state.
@interface PESThermalHUD : UIView
@property(nonatomic, strong) UILabel *fpsLabel;
@property(nonatomic, strong) UILabel *frameTimeLabel;
@property(nonatomic, strong) UILabel *memoryLabel;
@property(nonatomic, strong) UILabel *availableLabel;
@property(nonatomic, strong) UILabel *thermalLabel;
@property(nonatomic, strong) UIView *thermalDot;
@property(nonatomic, strong) UIView *batteryBody;   // outline of the battery
@property(nonatomic, strong) UIView *batteryNub;    // the little tip
@property(nonatomic, strong) UIView *batteryFill;   // how full, by width
@property(nonatomic, strong) UILabel *batteryLabel; // "แบต 85%" (⚡ while charging)
@property(nonatomic, strong) UILabel *clockLabel;   // "เวลา 23:48", right of the battery
- (void)updateFPS:(double)fps thermalState:(NSProcessInfoThermalState)state;
- (void)applySettings;
@end

@implementation PESThermalHUD
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor colorWithWhite:0.02 alpha:0.42];
    self.layer.cornerRadius = 8.0;
    self.layer.borderWidth = 0.5;
    self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.10].CGColor;
    self.clipsToBounds = YES;

    self.fpsLabel = [UILabel new];
    self.fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:18 weight:UIFontWeightBold];
    self.fpsLabel.textColor = UIColor.whiteColor;
    self.fpsLabel.textAlignment = NSTextAlignmentRight;
    [self addSubview:self.fpsLabel];

    self.frameTimeLabel = [UILabel new];
    self.frameTimeLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightMedium];
    self.frameTimeLabel.textColor = [UIColor colorWithWhite:1 alpha:0.62];
    self.frameTimeLabel.textAlignment = NSTextAlignmentLeft;
    [self addSubview:self.frameTimeLabel];

    self.memoryLabel = [UILabel new];
    self.memoryLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    self.memoryLabel.textColor = UIColor.whiteColor;
    [self addSubview:self.memoryLabel];

    self.availableLabel = [UILabel new];
    self.availableLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.availableLabel.textColor = UIColor.whiteColor;
    [self addSubview:self.availableLabel];

    self.thermalDot = [UIView new];
    self.thermalDot.layer.cornerRadius = 5.5;
    [self addSubview:self.thermalDot];

    self.thermalLabel = [UILabel new];
    self.thermalLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [self addSubview:self.thermalLabel];

    // Battery: a drawn battery outline whose inner bar shows the charge, plus a
    // "แบต NN%" label. The device only reports the level once monitoring is on.
    UIDevice.currentDevice.batteryMonitoringEnabled = YES;
    self.batteryBody = [UIView new];
    self.batteryBody.layer.borderWidth = 1.0;
    self.batteryBody.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.85].CGColor;
    self.batteryBody.layer.cornerRadius = 2.0;
    [self addSubview:self.batteryBody];
    self.batteryFill = [UIView new];
    self.batteryFill.layer.cornerRadius = 1.0;
    [self.batteryBody addSubview:self.batteryFill];
    self.batteryNub = [UIView new];
    self.batteryNub.backgroundColor = [UIColor colorWithWhite:1 alpha:0.85];
    self.batteryNub.layer.cornerRadius = 0.5;
    [self addSubview:self.batteryNub];
    self.batteryLabel = [UILabel new];
    self.batteryLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    self.batteryLabel.textColor = UIColor.whiteColor;
    [self addSubview:self.batteryLabel];
    self.clockLabel = [UILabel new];
    self.clockLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    self.clockLabel.textColor = UIColor.whiteColor;
    [self addSubview:self.clockLabel];

    [self applySettings];
    return self;
}
- (void)applySettings {
    // "hud_alpha" fades the whole HUD (frame, text and dot) so it covers less of the pitch.
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    double alpha = [d objectForKey:@"hud_alpha"] ? [d doubleForKey:@"hud_alpha"] : 0.7;
    if (!std::isfinite(alpha)) alpha = 0.7;
    alpha = MIN(1.0, MAX(0.15, alpha));
    self.alpha = alpha;
    self.backgroundColor = [UIColor colorWithWhite:0.02 alpha:alpha < 0.5 ? 0.25 : 0.42];
    self.layer.borderColor = [UIColor colorWithWhite:1 alpha:alpha < 0.5 ? 0.0 : 0.10].CGColor;
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.bounds);
    CGFloat height = CGRectGetHeight(self.bounds);
    CGFloat scale = MIN(width / 220.0, height / 86.0);
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    CGFloat preferredFPS = [d objectForKey:@"hud_fps_size"] ? [d doubleForKey:@"hud_fps_size"] : 11.0;
    self.fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:MIN(20.0, MAX(15.0, preferredFPS + 7.0)) * scale weight:UIFontWeightBold];
    self.frameTimeLabel.font = [UIFont monospacedDigitSystemFontOfSize:15.0 * scale weight:UIFontWeightMedium];
    self.memoryLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 * scale weight:UIFontWeightSemibold];
    self.availableLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 * scale weight:UIFontWeightMedium];
    self.thermalLabel.font = [UIFont systemFontOfSize:12.0 * scale weight:UIFontWeightSemibold];
    self.batteryLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 * scale weight:UIFontWeightSemibold];
    self.clockLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 * scale weight:UIFontWeightSemibold];
    CGFloat inset = 11.0 * scale;
    CGFloat topRowY = 3.0 * scale;
    self.fpsLabel.frame = CGRectMake(inset, topRowY, width * 0.57 - inset, 23.0 * scale);
    self.frameTimeLabel.frame = CGRectMake(width * 0.60, topRowY, width * 0.36, 23.0 * scale);
    self.memoryLabel.frame = CGRectMake(inset, 28.0 * scale, width * 0.49, 19.0 * scale);
    self.availableLabel.frame = CGRectMake(width * 0.51, 28.0 * scale, width * 0.45, 19.0 * scale);
    // Battery row: the drawn battery, then "แบต NN%".
    CGFloat batY = 48.0 * scale;
    CGFloat batBodyW = 22.0 * scale, batBodyH = 11.0 * scale;
    self.batteryBody.layer.borderWidth = MAX(0.75, 1.0 * scale);
    self.batteryBody.layer.cornerRadius = 2.0 * scale;
    self.batteryBody.frame = CGRectMake(inset + 2.0 * scale, batY, batBodyW, batBodyH);
    self.batteryNub.layer.cornerRadius = 0.5 * scale;
    self.batteryNub.frame = CGRectMake(CGRectGetMaxX(self.batteryBody.frame), batY + batBodyH * 0.3,
                                       2.0 * scale, batBodyH * 0.4);
    self.batteryLabel.frame = CGRectMake(inset + 2.0 * scale + batBodyW + 8.0 * scale, batY - 3.0 * scale,
                                         width * 0.51 - inset - batBodyW - 12.0 * scale, 18.0 * scale);
    // Clock on the same row, lined up with the "ว่าง" column above.
    self.clockLabel.frame = CGRectMake(width * 0.51, batY - 3.0 * scale, width * 0.45, 18.0 * scale);
    self.thermalDot.layer.cornerRadius = 5.5 * scale;
    self.thermalDot.frame = CGRectMake(inset + 2.0 * scale, height - 19.0 * scale, 11.0 * scale, 11.0 * scale);
    self.thermalLabel.frame = CGRectMake(inset + 23.0 * scale, height - 22.0 * scale, width - inset - 34.0 * scale, 18.0 * scale);
    [self layoutBatteryFill];
}

// Fill width tracks the charge; the inset keeps it inside the 1px border.
- (void)layoutBatteryFill {
    const float level = UIDevice.currentDevice.batteryLevel; // 0..1, or -1 unknown
    const CGRect inner = CGRectInset(self.batteryBody.bounds, 1.5, 1.5);
    const CGFloat frac = level < 0 ? 0.0 : MIN(1.0f, MAX(0.0f, level));
    self.batteryFill.frame = CGRectMake(inner.origin.x, inner.origin.y,
                                        inner.size.width * frac, inner.size.height);
}
- (void)updateFPS:(double)fps thermalState:(NSProcessInfoThermalState)state {
    const double safeFPS = std::isfinite(fps) && fps > 0.0 ? fps : 0.0;
    self.fpsLabel.text = [NSString stringWithFormat:@"%.0f FPS", safeFPS];
    self.frameTimeLabel.text = safeFPS > 0.0
        ? [NSString stringWithFormat:@"%.1f ms", 1000.0 / safeFPS] : @"— ms";

    // Physical footprint, the figure iOS ends apps by (it counts GPU memory).
    task_vm_info_data_t taskInfo = {};
    mach_msg_type_number_t taskCount = TASK_VM_INFO_COUNT;
    kern_return_t taskResult = task_info(mach_task_self(), TASK_VM_INFO,
        (task_info_t)&taskInfo, &taskCount);
    if (taskResult == KERN_SUCCESS) {
        const double appUsedGB = (double)taskInfo.phys_footprint / (1024.0 * 1024.0 * 1024.0);
        self.memoryLabel.text = [NSString stringWithFormat:@"RAM App %.2f GB", appUsedGB];
    } else {
        self.memoryLabel.text = @"RAM App —";
    }

    vm_statistics64_data_t vmStats = {};
    mach_msg_type_number_t vmCount = HOST_VM_INFO64_COUNT;
    kern_return_t vmResult = host_statistics64(mach_host_self(), HOST_VM_INFO64,
        (host_info64_t)&vmStats, &vmCount);
    if (vmResult == KERN_SUCCESS) {
        const uint64_t availablePages = (uint64_t)vmStats.free_count
            + (uint64_t)vmStats.inactive_count + (uint64_t)vmStats.speculative_count;
        const double availableGB = (double)availablePages * (double)vm_page_size
            / (1024.0 * 1024.0 * 1024.0);
        self.availableLabel.text = [NSString stringWithFormat:@"Livre %.2f GB", availableGB];
    } else {
        self.availableLabel.text = @"Livre —";
    }

    UIColor *thermalColor = UIColor.systemGreenColor;
    NSString *thermalText = @"Temp: Normal";
    switch (state) {
        case NSProcessInfoThermalStateFair:
            thermalColor = UIColor.systemYellowColor; thermalText = @"Temp: Morno"; break;
        case NSProcessInfoThermalStateSerious:
            thermalColor = UIColor.systemOrangeColor; thermalText = @"Temp: Quente"; break;
        case NSProcessInfoThermalStateCritical:
            thermalColor = UIColor.systemRedColor; thermalText = @"Temp: Muito Quente"; break;
        case NSProcessInfoThermalStateNominal:
        default: break;
    }
    self.thermalDot.backgroundColor = thermalColor;
    self.thermalLabel.text = thermalText;
    self.thermalLabel.textColor = thermalColor;

    // Battery: colour the fill by how much is left (green > 20%, amber ≤ 20%,
    // red ≤ 10%; green while charging), and show the percentage with a ⚡ when
    // plugged in.
    UIDevice *dev = UIDevice.currentDevice;
    const float level = dev.batteryLevel;          // 0..1, -1 when unknown
    const UIDeviceBatteryState bState = dev.batteryState;
    const BOOL charging = (bState == UIDeviceBatteryStateCharging || bState == UIDeviceBatteryStateFull);
    if (level < 0.0f) {
        self.batteryLabel.text = @"Bateria —";
        self.batteryFill.backgroundColor = [UIColor colorWithWhite:1 alpha:0.5];
    } else {
        const int pct = (int)std::lround(level * 100.0);
        self.batteryLabel.text = charging
            ? [NSString stringWithFormat:@"Bateria %d%% ⚡", pct]
            : [NSString stringWithFormat:@"Bateria %d%%", pct];
        UIColor *fillColor = UIColor.systemGreenColor;
        if (!charging && level <= 0.10f)      fillColor = UIColor.systemRedColor;
        else if (!charging && level <= 0.20f) fillColor = UIColor.systemYellowColor;
        self.batteryFill.backgroundColor = fillColor;
    }

    // Clock: the phone's local time, 24-hour.
    static NSDateFormatter *clockFormat = [] {
        NSDateFormatter *f = [NSDateFormatter new];
        f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        f.dateFormat = @"HH:mm";
        return f;
    }();
    self.clockLabel.text = [NSString stringWithFormat:@"Hora %@", [clockFormat stringFromDate:NSDate.date]];
    [self layoutBatteryFill];
}
@end

// ---- the floating quick-control ball --------------------------------------------
// A small round "⚽" button that floats over the game. Drag it anywhere; tap it
// to open a little panel with: HUD on/off, the control buttons' opacity, and the
// ball's own opacity. Its position and the ball opacity are remembered.
@interface PESQuickBall : UIView
@property(nonatomic, copy) void (^onHudToggle)(BOOL on);
@property(nonatomic, copy) void (^onControlOpacity)(CGFloat a);
@property(nonatomic, copy) void (^onHudOpacity)(CGFloat a);
@end

@implementation PESQuickBall {
    UILabel* _face;
    UIView* _panel;
    CGPoint _grabOffset;
    BOOL _dragged;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;
    _face = [[UILabel alloc] initWithFrame:self.bounds];
    _face.text = @"⚽";
    _face.textAlignment = NSTextAlignmentCenter;
    _face.font = [UIFont systemFontOfSize:frame.size.width * 0.74];
    _face.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _face.layer.shadowColor = UIColor.blackColor.CGColor;
    _face.layer.shadowOpacity = 0.55;
    _face.layer.shadowRadius = 3.0;
    _face.layer.shadowOffset = CGSizeMake(0, 1);
    // The ball never changes shape, so cache it as a bitmap. Without this a layer
    // shadow with no shadowPath is re-rendered off-screen every time the ball moves,
    // which makes dragging stutter; rasterising makes a drag just blit the cache.
    _face.layer.shouldRasterize = YES;
    _face.layer.rasterizationScale = UIScreen.mainScreen.scale;
    [self addSubview:_face];

    UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [self addGestureRecognizer:pan];
    UITapGestureRecognizer* tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap:)];
    [self addGestureRecognizer:tap];

    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    const CGFloat ba = [d objectForKey:@"ball_alpha"]
        ? std::clamp<CGFloat>([d doubleForKey:@"ball_alpha"], 0.2, 1.0) : 0.85;
    self.alpha = ba;
    return self;
}

- (void)onPan:(UIPanGestureRecognizer*)g {
    UIView* parent = self.superview;
    if (!parent) return;
    if (g.state == UIGestureRecognizerStateBegan) { _dragged = YES; [self hidePanel]; }
    CGPoint t = [g translationInView:parent];
    [g setTranslation:CGPointZero inView:parent];
    CGPoint c = self.center;
    c.x += t.x; c.y += t.y;
    const CGFloat r = self.bounds.size.width * 0.5;
    c.x = std::clamp<CGFloat>(c.x, r, parent.bounds.size.width - r);
    c.y = std::clamp<CGFloat>(c.y, r, parent.bounds.size.height - r);
    self.center = c;
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
        if (parent.bounds.size.width > 0 && parent.bounds.size.height > 0) {
            [d setDouble:double(c.x / parent.bounds.size.width) forKey:@"ball_x"];
            [d setDouble:double(c.y / parent.bounds.size.height) forKey:@"ball_y"];
        }
    }
}

- (void)onTap:(UITapGestureRecognizer*)g {
    if (_panel) [self hidePanel]; else [self showPanel];
}

- (void)applyBallOpacity:(CGFloat)a {
    a = std::clamp<CGFloat>(a, 0.2, 1.0);
    self.alpha = a;
    [NSUserDefaults.standardUserDefaults setDouble:double(a) forKey:@"ball_alpha"];
}

- (void)hidePanel { [_panel removeFromSuperview]; _panel = nil; }

- (UISlider*)sliderValue:(CGFloat)v action:(SEL)sel {
    UISlider* s = [[UISlider alloc] init];
    s.minimumValue = 0.2f; s.maximumValue = 1.0f; s.value = float(v);
    s.minimumTrackTintColor = PESLime();
    [s addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    return s;
}

- (UILabel*)caption:(NSString*)text {
    UILabel* l = [UILabel new];
    l.text = text;
    l.textColor = UIColor.whiteColor;
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    return l;
}

- (void)showPanel {
    UIView* parent = self.superview;
    if (!parent) return;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;

    const CGFloat W = 250, H = 230, pad = 14;
    UIView* p = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, H)];
    p.backgroundColor = [PESThemeBG() colorWithAlphaComponent:0.96];
    p.layer.cornerRadius = 16;
    p.layer.borderWidth = 1;
    p.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;

    UILabel* title = [self caption:@"Menu Rápido"];
    title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    title.frame = CGRectMake(pad, 10, W - pad * 2, 20);
    [p addSubview:title];

    // HUD on/off
    UILabel* hudL = [self caption:@"Mostrar HUD"];
    hudL.frame = CGRectMake(pad, 40, 120, 26);
    [p addSubview:hudL];
    UISwitch* hud = [[UISwitch alloc] init];
    hud.on = [d objectForKey:@"show_fps"] ? [d boolForKey:@"show_fps"] : YES;
    hud.onTintColor = PESLime();
    hud.transform = CGAffineTransformMakeScale(0.82, 0.82);
    hud.frame = CGRectMake(W - pad - 52, 38, 52, 30);
    [hud addTarget:self action:@selector(hudChanged:) forControlEvents:UIControlEventValueChanged];
    [p addSubview:hud];

    // Control-buttons opacity
    UILabel* c1 = [self caption:@"Opacidade dos Botões"];
    c1.frame = CGRectMake(pad, 78, W - pad * 2, 18);
    [p addSubview:c1];
    const CGFloat opac = [d objectForKey:@"opacity"]
        ? std::clamp<CGFloat>([[d stringForKey:@"opacity"] doubleValue], 0.2, 1.0) : 0.8;
    UISlider* s1 = [self sliderValue:opac action:@selector(controlOpacityChanged:)];
    s1.frame = CGRectMake(pad, 98, W - pad * 2, 24);
    [p addSubview:s1];

    // Ball opacity
    UILabel* c2 = [self caption:@"Opacidade da Bola"];
    c2.frame = CGRectMake(pad, 126, W - pad * 2, 18);
    [p addSubview:c2];
    UISlider* s2 = [self sliderValue:self.alpha action:@selector(ballOpacityChanged:)];
    s2.frame = CGRectMake(pad, 146, W - pad * 2, 24);
    [p addSubview:s2];

    // HUD opacity (the same "hud_alpha" as Settings -> ความทึบ HUD)
    UILabel* c3 = [self caption:@"Opacidade do HUD"];
    c3.frame = CGRectMake(pad, 174, W - pad * 2, 18);
    [p addSubview:c3];
    double hudA = [d objectForKey:@"hud_alpha"] ? [d doubleForKey:@"hud_alpha"] : 0.7;
    if (!std::isfinite(hudA)) hudA = 0.7;
    UISlider* s3 = [self sliderValue:std::clamp<CGFloat>(hudA, 0.2, 1.0) action:@selector(hudOpacityChanged:)];
    s3.frame = CGRectMake(pad, 194, W - pad * 2, 24);
    [p addSubview:s3];

    // Place the panel beside the ball, clamped to the parent.
    CGFloat px = self.frame.origin.x + self.frame.size.width + 8;
    if (px + W > parent.bounds.size.width) px = self.frame.origin.x - W - 8;
    if (px < 8) px = 8;
    CGFloat py = self.center.y - H * 0.5;
    py = std::clamp<CGFloat>(py, 8, parent.bounds.size.height - H - 8);
    p.frame = CGRectMake(px, py, W, H);
    [parent addSubview:p];
    _panel = p;
}

- (void)hudChanged:(UISwitch*)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"show_fps"];
    if (self.onHudToggle) self.onHudToggle(sw.on);
}
- (void)controlOpacityChanged:(UISlider*)s {
    if (self.onControlOpacity) self.onControlOpacity(s.value);
}
- (void)ballOpacityChanged:(UISlider*)s {
    [self applyBallOpacity:s.value];
}
- (void)hudOpacityChanged:(UISlider*)s {
    // Stored as text, like the Settings page's choices ("0.7").
    [NSUserDefaults.standardUserDefaults setObject:[NSString stringWithFormat:@"%.2f", s.value] forKey:@"hud_alpha"];
    if (self.onHudOpacity) self.onHudOpacity(s.value);
}
@end

// ---- the screen -----------------------------------------------------------------
@interface PESViewController : UIViewController <UIDocumentPickerDelegate, UITextFieldDelegate>
- (void)showLauncherSettingsCategory:(NSString*)category;
- (void)showLauncherSettingChoice:(NSDictionary*)item category:(NSString*)category;
- (void)startGameDownload:(NSURL*)url;
- (void)startGameDownload:(NSURL*)url headers:(NSDictionary<NSString *, NSString *> *)headers;
- (void)openDownloadPopup:(NSURL*)url;
- (void)downloadMainGame;
- (void)downloadCustomURL;
- (void)pauseGameDownload;
- (void)resumeGameDownload;
- (void)cancelGameDownload;
@end

@implementation PESViewController
{
    PESGameView* _game;
    PESTouchControls* _touch;
    UILabel* _status;
    PESThermalHUD* _thermalHUD;
    double _fpsShown;
    CADisplayLink* _tick;
    NSTimer* _waitForFiles;
    bool _statusGone;
    bool _padConnected[4];
    UIButton* _chooseISO;
    UIView* _launcher;
    UIImageView* _poster;
    UIView* _posterShade;
    UILabel* _brand;
    UIButton* _playButton;
    UIButton* _settingsButton;
    UIButton* _aboutButton;
    UIButton* _modsButton;
    bool _playRequested;
    bool _pickingMods;
    bool _pickingKey;
    bool _swappingPage;   // a settings page is replacing another: show it without a slide
    bool _keyTimeChecked;    // set for the one PLAY that follows a passed network-time check
    bool _pickingSaves;     // the document picker is choosing save / option files
    UIButton* _saveButton;  // "install save file" button on the launcher
    UIButton* _keyButton;   // key manager (JOJOMORTAL.key details)
    UIButton* _filesButton;
    PESDownloadManager* _downloadManager;
    UIButton* _downloadControlsButton;
    UIButton* _bugReportButton;
    UIView* _downloadPanel;
    UIButton* _downloadMainButton;
    UIButton* _downloadURLButton;
    UIButton* _downloadBackupButton;
    UIProgressView* _downloadProgress;
    UILabel* _downloadInfo;
    UILabel* _downloadStatus;
    UIButton* _pauseButton;
    UIButton* _resumeButton;
    UIButton* _cancelButton;
    UIViewController* _settingsController;
    UIButton* _pickISOButton;       // install page: choose the ISO (or its pieces) in Files
    UITextField* _linkField;        // install page: the player's own link to their backup
    UIButton* _linkGoButton;
    UIButton* _airdropButton;
    UIView* _tvNote;        // shown on the phone while the game is on the TV
    bool _onTV;             // an external display is driving the game
    PESQuickBall* _ball;    // floating quick-control ball
    AVAudioPlayer* _launcherMusic; // background song on the launcher (Documents/Music)
    bool _ballShown;        // last tick's ball visibility, to bring to front only on change
    bool _wasRepairing;     // last tick's patch-unpack state, to resume start when it ends
    UIButton* _updateButton;      // manual "check for update" button on the launcher
    UIView* _updateCheckOverlay;  // centered "checking for update" notice
    bool _updateChecking;         // a check is already in flight
    UIButton* _patchStoreButton;  // "download patch" button on the launcher
    NSArray<NSDictionary*>* _storePatches;  // store/patches.json, fetched when the store opens
    NSArray<NSDictionary*>* _storeSaves;    // store/saves.json
}

- (void)loadView
{
    _game = [[PESGameView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    _game.backgroundColor = UIColor.blackColor;
    self.view = _game;
    // Attach to the process-wide coordinator before observing restoration events.
    // Otherwise a task restored at launch can notify while this ivar is still nil.
    _downloadManager = [PESDownloadManager sharedManager];

    _touch = [[PESTouchControls alloc] initWithFrame:_game.bounds];
    _touch.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _touch.hidden = YES;
    [_game addSubview:_touch];

    _launcher = [[UIView alloc] initWithFrame:_game.bounds];
    _launcher.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _launcher.backgroundColor = [UIColor colorWithRed:0.015 green:0.025 blue:0.055 alpha:1];
    [_game addSubview:_launcher];

    NSString* posterPath = [[NSBundle mainBundle] pathForResource:@"pes2018-launcher" ofType:@"jpg"];
    if (posterPath) {
        _poster = [[UIImageView alloc] initWithImage:[UIImage imageWithContentsOfFile:posterPath]];
        _poster.frame = _launcher.bounds;
        _poster.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _poster.contentMode = UIViewContentModeScaleAspectFill;
        _poster.clipsToBounds = YES;
        [_launcher addSubview:_poster];
    }

    _posterShade = [[UIView alloc] initWithFrame:_launcher.bounds];
    _posterShade.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _posterShade.backgroundColor = [UIColor colorWithWhite:0 alpha:0.0];   // the night-pitch artwork carries its own vignette
    [_launcher addSubview:_posterShade];

    _brand = [[UILabel alloc] initWithFrame:CGRectZero];
    _brand.text = @"PES 2018";
    _brand.textColor = UIColor.whiteColor;
    _brand.font = [UIFont systemFontOfSize:38 weight:UIFontWeightBlack];
    _brand.adjustsFontSizeToFitWidth = YES;
    _brand.minimumScaleFactor = 0.65;
    [_launcher addSubview:_brand];

    UILabel* subtitle = [[UILabel alloc] initWithFrame:CGRectZero];
    subtitle.text = @"Xbox 360 · iOS Native Port · PT-BR";
    subtitle.textColor = [UIColor colorWithRed:0.80 green:0.93 blue:0.86 alpha:0.85];
    subtitle.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    subtitle.tag = 1702;
    [_launcher addSubview:subtitle];

    // The lime accent bar under the title.
    UIView* accent = [[UIView alloc] initWithFrame:CGRectZero];
    accent.backgroundColor = PESLime();
    accent.tag = 1704;
    [_launcher addSubview:accent];

    UILabel* version = [[UILabel alloc] initWithFrame:CGRectZero];
    version.text = @"PES2018 Launcher v1.0.0 (PT-BR) · iOS";
    version.textColor = [UIColor colorWithRed:0.60 green:0.68 blue:0.73 alpha:1];
    version.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    version.textAlignment = NSTextAlignmentLeft;
    version.tag = 1703;
    [_launcher addSubview:version];

    UILabel* credit = [[UILabel alloc] initWithFrame:CGRectZero];
    credit.text = @"by JOJOMORTAL no youtube";
    credit.textColor = PESLime();
    credit.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    credit.textAlignment = NSTextAlignmentLeft;
    credit.tag = 1706;
    [_launcher addSubview:credit];
    credit.userInteractionEnabled = YES;
    [credit addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openJojomortalYouTube)]];


    // Memory-unlock status: whether the re-signed app kept the increased-memory
    // entitlement (4 GB phones crash at full time without it). Tapping it explains.
    UILabel* mem = [[UILabel alloc] initWithFrame:CGRectZero];
    mem.tag = 1705;
    mem.textAlignment = NSTextAlignmentRight;
    mem.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
    mem.userInteractionEnabled = YES;
    [mem addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(showMemoryInfo)]];
    [_launcher addSubview:mem];
    [self refreshMemoryBadge:mem];

    _filesButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_filesButton setTitle:@"📁  Arquivos" forState:UIControlStateNormal];
    [_filesButton addTarget:self action:@selector(showGameManager) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_filesButton];
    [_launcher addSubview:_filesButton];

    _settingsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_settingsButton setTitle:@"⚙  Configurações" forState:UIControlStateNormal];
    [_settingsButton addTarget:self action:@selector(showLauncherSettings) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_settingsButton];
    [_launcher addSubview:_settingsButton];

    _aboutButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_aboutButton setTitle:@"ⓘ  Sobre" forState:UIControlStateNormal];
    [_aboutButton addTarget:self action:@selector(showAbout) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_aboutButton];
    [_launcher addSubview:_aboutButton];

    _bugReportButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_bugReportButton setTitle:@"🐞  Reportar Bug" forState:UIControlStateNormal];
    [_bugReportButton addTarget:self action:@selector(showBugReport) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_bugReportButton];
    [_launcher addSubview:_bugReportButton];

    _updateButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_updateButton setTitle:@"⟳  Atualizar" forState:UIControlStateNormal];
    [_updateButton addTarget:self action:@selector(checkForUpdateTapped) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_updateButton];
    [_launcher addSubview:_updateButton];

    _patchStoreButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_patchStoreButton setTitle:@"🧩  Patches" forState:UIControlStateNormal];
    [_patchStoreButton addTarget:self action:@selector(showPatchStore) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_patchStoreButton];
    [_launcher addSubview:_patchStoreButton];

    _saveButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_saveButton setTitle:@"💾  Saves" forState:UIControlStateNormal];
    [_saveButton addTarget:self action:@selector(showSaveStore) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_saveButton];
    [_launcher addSubview:_saveButton];

    _keyButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_keyButton setTitle:@"🔑  Chave" forState:UIControlStateNormal];
    [_keyButton addTarget:self action:@selector(showKeyManager) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_keyButton];
    [_launcher addSubview:_keyButton];

    _playButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_playButton setTitle:@"▶  JOGAR" forState:UIControlStateNormal];
    [_playButton addTarget:self action:@selector(playGame) forControlEvents:UIControlEventTouchUpInside];
    _playButton.hidden = YES; // shown only after a complete game install is verified
    [self stylePlayButton:_playButton];

    _downloadPanel = [[UIView alloc] initWithFrame:CGRectZero];
    _downloadPanel.backgroundColor = [UIColor colorWithRed:0.024 green:0.071 blue:0.047 alpha:0.70];
    _downloadPanel.layer.cornerRadius = 18;
    _downloadPanel.layer.borderWidth = 1.0;
    _downloadPanel.layer.borderColor = [PESLime() colorWithAlphaComponent:0.28].CGColor;
    [_launcher addSubview:_downloadPanel];
    // PLAY sits on the left, under the title; the panel on the right never overlaps it.
    [_launcher addSubview:_playButton];

    UILabel* gameTitle = [[UILabel alloc] initWithFrame:CGRectZero];
    gameTitle.text = @"Status do Jogo";
    gameTitle.textColor = UIColor.whiteColor;
    gameTitle.font = [UIFont systemFontOfSize:21 weight:UIFontWeightBold];
    gameTitle.tag = 1710;
    [_downloadPanel addSubview:gameTitle];

    _downloadInfo = [[UILabel alloc] initWithFrame:CGRectZero];
    _downloadInfo.text = @"Sua própria ISO pelo app Arquivos";
    _downloadInfo.textColor = [UIColor colorWithRed:0.74 green:0.80 blue:0.87 alpha:1];
    _downloadInfo.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _downloadInfo.numberOfLines = 2;
    [_downloadPanel addSubview:_downloadInfo];

    _downloadMainButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_downloadMainButton setTitle:@"⬇  Baixar Jogo (Link Principal) · GoFile" forState:UIControlStateNormal];
    [_downloadMainButton addTarget:self action:@selector(downloadMainGame) forControlEvents:UIControlEventTouchUpInside];
    [self styleLauncherButton:_downloadMainButton primary:YES];
    _downloadMainButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    [_downloadPanel addSubview:_downloadMainButton];
    _downloadMainButton.hidden = YES;   // PES 2018: no game download links; the player adds their own ISO in Files

    _downloadURLButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_downloadURLButton setTitle:@"⬇  Download Alternativo 2 · Pixeldrain" forState:UIControlStateNormal];
    [_downloadURLButton addTarget:self action:@selector(downloadBackupGame) forControlEvents:UIControlEventTouchUpInside];
    [self styleLauncherButton:_downloadURLButton primary:NO];
    _downloadURLButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [_downloadPanel addSubview:_downloadURLButton];
    _downloadURLButton.hidden = YES;   // PES 2018: no game download links; the player adds their own ISO in Files

    _downloadBackupButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_downloadBackupButton setTitle:@"⬇  Download Alternativo 3 · Google Drive" forState:UIControlStateNormal];
    [_downloadBackupButton addTarget:self action:@selector(downloadCustomURL) forControlEvents:UIControlEventTouchUpInside];
    [self styleLauncherButton:_downloadBackupButton primary:NO];
    _downloadBackupButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [_downloadPanel addSubview:_downloadBackupButton];
    _downloadBackupButton.hidden = YES;   // PES 2018: no game download links; the player adds their own ISO in Files

    UILabel* statusRows = [[UILabel alloc] initWithFrame:CGRectZero];
    statusRows.numberOfLines = 0;
    statusRows.tag = 1720;
    [_downloadPanel addSubview:statusRows];

    // ---- install page (shown until the game is installed) ----
    _pickISOButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_pickISOButton setTitle:@"📁  Selecionar ISO do Files" forState:UIControlStateNormal];
    [_pickISOButton addTarget:self action:@selector(chooseGameImage) forControlEvents:UIControlEventTouchUpInside];
    [self stylePlayButton:_pickISOButton];
    [_downloadPanel addSubview:_pickISOButton];

    UILabel* orLabel = [UILabel new];
    orLabel.text = @"ou  ·  baixe do seu próprio link";
    orLabel.textColor = [UIColor colorWithRed:0.74 green:0.80 blue:0.87 alpha:1];
    orLabel.tag = 1721;
    [_downloadPanel addSubview:orLabel];

    _linkField = [UITextField new];
    _linkField.placeholder = @"Cole o link do seu arquivo de backup…";
    _linkField.attributedPlaceholder = [[NSAttributedString alloc] initWithString:@"Cole o link do seu arquivo de backup…"
        attributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.42]}];
    _linkField.textColor = UIColor.whiteColor;
    _linkField.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
    _linkField.layer.cornerRadius = 10;
    _linkField.layer.borderWidth = 1;
    _linkField.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.2].CGColor;
    _linkField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 10)];
    _linkField.leftViewMode = UITextFieldViewModeAlways;
    _linkField.keyboardType = UIKeyboardTypeURL;
    _linkField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _linkField.autocorrectionType = UITextAutocorrectionTypeNo;
    _linkField.returnKeyType = UIReturnKeyGo;
    _linkField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _linkField.delegate = self;
    _linkField.text = [NSUserDefaults.standardUserDefaults stringForKey:@"own_game_link"];
    [_downloadPanel addSubview:_linkField];

    _linkGoButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_linkGoButton setTitle:@"Baixar" forState:UIControlStateNormal];
    [_linkGoButton setTitleColor:PESLime() forState:UIControlStateNormal];
    _linkGoButton.backgroundColor = [PESLime() colorWithAlphaComponent:0.15];
    _linkGoButton.layer.cornerRadius = 10;
    _linkGoButton.layer.borderWidth = 1;
    _linkGoButton.layer.borderColor = PESLime().CGColor;
    [_linkGoButton addTarget:self action:@selector(downloadOwnLink) forControlEvents:UIControlEventTouchUpInside];
    [_downloadPanel addSubview:_linkGoButton];

    UILabel* linkHint = [UILabel new];
    linkHint.text = @"Link direto, Google Drive ou GoFile · ISO única · Suporta pausa";
    linkHint.textColor = [UIColor colorWithRed:0.60 green:0.68 blue:0.73 alpha:1];
    linkHint.adjustsFontSizeToFitWidth = YES;
    linkHint.minimumScaleFactor = 0.7;
    linkHint.tag = 1722;
    [_downloadPanel addSubview:linkHint];

    _airdropButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_airdropButton setTitle:@"💻  Transferir do PC via AirDrop / Finder (Como fazer)" forState:UIControlStateNormal];
    [_airdropButton addTarget:self action:@selector(showTransferHelp) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_airdropButton];
    [_downloadPanel addSubview:_airdropButton];

    // The install steps, on the left in PLAY's place until the game is installed.
    UILabel* steps = [UILabel new];
    steps.numberOfLines = 0;
    steps.tag = 1730;
    [_launcher addSubview:steps];

    _status = [[UILabel alloc] initWithFrame:CGRectZero];
    _status.numberOfLines = 1;
    _status.textColor = UIColor.whiteColor;
    _status.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _status.text = @"🔴 Jogo não encontrado · Selecione ou importe a ISO";
    [_downloadPanel addSubview:_status];

    _downloadStatus = [[UILabel alloc] initWithFrame:CGRectZero];
    _downloadStatus.numberOfLines = 1;
    _downloadStatus.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    _downloadStatus.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    _downloadStatus.text = @"Pronto para baixar";
    _downloadStatus.adjustsFontSizeToFitWidth = YES;
    _downloadStatus.minimumScaleFactor = 0.6;
    [_downloadPanel addSubview:_downloadStatus];

    _downloadProgress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    _downloadProgress.progressTintColor = [UIColor colorWithRed:0.05 green:0.62 blue:1 alpha:1];
    _downloadProgress.trackTintColor = [UIColor colorWithWhite:0.35 alpha:1];
    _downloadProgress.progress = 0;
    [_downloadPanel addSubview:_downloadProgress];

    _pauseButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_pauseButton setTitle:@"Ⅱ Pausa" forState:UIControlStateNormal];
    [_pauseButton addTarget:self action:@selector(pauseGameDownload) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_pauseButton];
    [_downloadPanel addSubview:_pauseButton];

    _resumeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_resumeButton setTitle:@"▶ Seguir" forState:UIControlStateNormal];
    [_resumeButton addTarget:self action:@selector(resumeGameDownload) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_resumeButton];
    [_downloadPanel addSubview:_resumeButton];

    _cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_cancelButton setTitle:@"✕ Parar" forState:UIControlStateNormal];
    [_cancelButton addTarget:self action:@selector(cancelGameDownload) forControlEvents:UIControlEventTouchUpInside];
    [self styleGlassButton:_cancelButton];
    [_downloadPanel addSubview:_cancelButton];

    _downloadControlsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _downloadControlsButton.hidden = YES;

    _chooseISO = [UIButton buttonWithType:UIButtonTypeSystem];
    _chooseISO.hidden = YES;
    _modsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _modsButton.hidden = YES;

    __weak typeof(self) weakSelf = self;
    [NSNotificationCenter.defaultCenter addObserverForName:PESDownloadStateDidChangeNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || note.object != self->_downloadManager) return;
            BOOL paused = [note.userInfo[@"paused"] boolValue];
            BOOL running = [note.userInfo[@"running"] boolValue];
            self->_pauseButton.enabled = running && !paused;
            self->_resumeButton.enabled = paused && !running;
            self->_cancelButton.enabled = running || paused;
            self->_downloadMainButton.enabled = !running && !paused;
            self->_downloadURLButton.enabled = !running && !paused;
            self->_downloadBackupButton.enabled = !running && !paused;
            int64_t received = [note.userInfo[@"received"] longLongValue];
            int64_t expected = [note.userInfo[@"expected"] longLongValue];
            if (expected > 0) {
                double fraction = std::max(0.0, std::min(1.0, double(received) / double(expected)));
                self->_downloadProgress.progress = (float)fraction;
                // Safari-style: amount, speed and time left, the speed smoothed so
                // the estimate does not jump with every callback.
                static double smoothedSpeed = 0;
                const double speed = [note.userInfo[@"speed"] doubleValue];
                if (speed > 0) smoothedSpeed = smoothedSpeed > 0 ? 0.8 * smoothedSpeed + 0.2 * speed : speed;
                NSString *rate = @"";
                if (smoothedSpeed > 0) {
                    const double left = double(expected - received) / smoothedSpeed;
                    NSString *eta = left >= 3600 ? [NSString stringWithFormat:@"restam %d h %d min", int(left / 3600), int(fmod(left, 3600) / 60)]
                                  : left >= 60 ? [NSString stringWithFormat:@"restam %d min", int(left / 60) + 1]
                                               : @"menos de 1 min";
                    rate = [NSString stringWithFormat:@"  ·  %.1f MB/s  ·  %@", smoothedSpeed / 1e6, eta];
                }
                self->_downloadStatus.text = [NSString stringWithFormat:@"Baixando  %.1f%%  ·  %.2f / %.2f GB%@",
                    100.0 * fraction, double(received) / 1e9, double(expected) / 1e9, rate];
            } else if ([note.userInfo[@"restored"] boolValue]) {
                self->_downloadStatus.text = @"Download restaurado · Verificando dados…";
            }
            if (paused) self->_downloadStatus.text = @"Download pausado · Pressione Continuar para retomar";
        }];
    [NSNotificationCenter.defaultCenter addObserverForName:@"PESInstallProgressDidChange"
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            NSString *message = note.userInfo[@"text"];
            double fraction = [note.userInfo[@"fraction"] doubleValue];
            if (fraction >= 0.0) {
                self->_downloadProgress.progress = (float)fraction;
                // InstallReport already formats a compact percentage. Do not
                // prepend a second percentage or duplicate the whole message.
                self->_downloadStatus.text = message.length ? message :
                    [NSString stringWithFormat:@"Instalando %.1f%%", 100.0 * fraction];
            } else {
                self->_downloadProgress.progress = 0.0f;
                self->_downloadStatus.text = message.length ? message : @"Instalando %.1f%%";
            }
            self->_downloadStatus.hidden = NO;
            [self->_downloadPanel bringSubviewToFront:self->_downloadStatus];
            self->_downloadMainButton.enabled = NO;
            self->_downloadURLButton.enabled = NO;
            self->_downloadBackupButton.enabled = NO;
        }];

    // Replay the manager snapshot in case background-task enumeration finished
    // before this view controller registered its observer.
    [_downloadManager publishCurrentState];

    _thermalHUD = [[PESThermalHUD alloc] initWithFrame:CGRectMake(0, 0, 220, 86)];
    _thermalHUD.hidden = YES;
    _thermalHUD.userInteractionEnabled = NO;
    [_game addSubview:_thermalHUD];

    // The floating quick-control ball: HUD on/off and the two opacities, always
    // reachable during a match without opening the settings page.
    _ball = [[PESQuickBall alloc] initWithFrame:CGRectMake(0, 0, 58, 58)];
    _ball.hidden = YES;
    _ball.onControlOpacity = ^(CGFloat a) {
        PESViewController* s = weakSelf; if (s) [s->_touch setControlOpacity:a];
    };
    _ball.onHudOpacity = ^(CGFloat) {
        PESViewController* s = weakSelf; if (s) [s->_thermalHUD applySettings];
    };
    _ball.onHudToggle = ^(BOOL on) {
        PESViewController* s = weakSelf; if (s) s->_thermalHUD.hidden = !(on && g_started.load());
    };
    [_game addSubview:_ball];

    // When a TV is plugged in over HDMI, the game moves to the TV and the phone
    // becomes the gamepad: keep the touch controls, and cover the (now blank)
    // game view with a "playing on TV" note.
    extern NSString* const kPESExternalDisplayChanged;
    [NSNotificationCenter.defaultCenter addObserverForName:kPESExternalDisplayChanged
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification* note) {
            self->_onTV = [note.object boolValue];
            [self showTVNote:self->_onTV];
        }];
    // An external display may already be connected at launch.
    if (@available(iOS 16.0, *)) {
        for (UIScene* s in UIApplication.sharedApplication.connectedScenes) {
            if ([s.session.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive]) {
                _onTV = YES; break;
            }
        }
        if (_onTV) [self showTVNote:YES];
    }
}

// Cover (or uncover) the game view on the phone with a "playing on TV" note.
- (void)showTVNote:(BOOL)on
{
    if (!on) { _tvNote.hidden = YES; return; }
    if (!_tvNote) {
        _tvNote = [[UIView alloc] initWithFrame:_game.bounds];
        _tvNote.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _tvNote.backgroundColor = [UIColor colorWithRed:0.015 green:0.025 blue:0.055 alpha:1];
        _tvNote.userInteractionEnabled = NO;   // touch passes through to the controls

        UILabel* label = [[UILabel alloc] initWithFrame:_tvNote.bounds];
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.numberOfLines = 0;
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:22 weight:UIFontWeightSemibold];
        label.text = @"📺 Jogando na TV\n\nUse o celular como controle";
        [_tvNote addSubview:label];
        // Below the touch controls, so the buttons stay usable on top.
        [_game insertSubview:_tvNote belowSubview:_touch];
    }
    _tvNote.frame = _game.bounds;
    _tvNote.hidden = NO;
    [_game insertSubview:_tvNote belowSubview:_touch];
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];

    // Responsive landscape layout: preserve the same composition on every
    // iPhone size while allowing the background to bleed to every screen edge.
    const CGRect bounds = _launcher.bounds;
    const CGFloat w = CGRectGetWidth(bounds), h = CGRectGetHeight(bounds);
    if (w < 1 || h < 1) return;

    const UIEdgeInsets safe = self.view.safeAreaInsets;
    const CGFloat referenceScale = MIN(w / 896.0, h / 414.0);
    const CGFloat scale = MIN(1.45, MAX(0.72, referenceScale));
    const BOOL compact = (h < 350 || w < 700);

    // Keep controls inside the usable landscape area; the artwork itself stays
    // full-bleed behind the safe areas.
    const CGFloat edgeX = MAX(10.0 * scale, safe.left + 7.0 * scale);
    const CGFloat edgeRight = MAX(10.0 * scale, safe.right + 7.0 * scale);
    const CGFloat edgeTop = MAX(7.0 * scale, safe.top + 5.0 * scale);
    const CGFloat edgeBottom = MAX(7.0 * scale, safe.bottom + 5.0 * scale);
    const CGFloat usableW = MAX(1.0, w - edgeX - edgeRight);

    _poster.frame = bounds;
    _posterShade.frame = bounds;
    {
        // "hud_scale" shrinks the HUD frame (and everything in it) so it covers less of the game.
        double hudScale = [NSUserDefaults.standardUserDefaults objectForKey:@"hud_scale"]
            ? [NSUserDefaults.standardUserDefaults doubleForKey:@"hud_scale"] : 0.75;
        if (!std::isfinite(hudScale)) hudScale = 0.75;
        hudScale = MIN(1.0, MAX(0.4, hudScale));
        const CGFloat hudW = 220.0 * scale * hudScale, hudH = 86.0 * scale * hudScale;
        _thermalHUD.frame = CGRectMake([NSUserDefaults.standardUserDefaults boolForKey:@"fps_top_right"]
            ? w - safe.right - hudW - 8.0 * scale : MAX(4.0 * scale, safe.left - 18.0 * scale),
            edgeTop + 2.0 * scale, hudW, hudH);
    }
    [_thermalHUD applySettings];

    // Place the floating ball from its saved spot (fraction of the view), or
    // the right edge, midway down, the first time.
    {
        NSUserDefaults* dd = NSUserDefaults.standardUserDefaults;
        const CGFloat ballD = MAX(48.0, 58.0 * scale);
        const CGFloat fx = [dd objectForKey:@"ball_x"] ? std::clamp<CGFloat>([dd doubleForKey:@"ball_x"], 0.0, 1.0) : 0.94;
        const CGFloat fy = [dd objectForKey:@"ball_y"] ? std::clamp<CGFloat>([dd doubleForKey:@"ball_y"], 0.0, 1.0) : 0.48;
        _ball.bounds = CGRectMake(0, 0, ballD, ballD);
        CGFloat cx = std::clamp<CGFloat>(w * fx, ballD * 0.5, w - ballD * 0.5);
        CGFloat cy = std::clamp<CGFloat>(h * fy, ballD * 0.5, h - ballD * 0.5);
        _ball.center = CGPointMake(cx, cy);
    }

    // Two columns: title, PLAY and the menu on the left; the game-status card on the right.
    const CGFloat colGap = 18.0 * scale;
    const CGFloat panelW = MIN(330.0 * scale, usableW * 0.38);
    const CGFloat leftW = usableW - panelW - colGap;
    const CGFloat leftX = edgeX + 14.0 * scale;

    _brand.font = [UIFont systemFontOfSize:MIN(64.0, MAX(34.0, 54.0 * scale)) weight:UIFontWeightBlack];
    _brand.frame = CGRectMake(leftX, edgeTop + 22.0 * scale, leftW * 0.92, 58.0 * scale);
    UIView* accent = [_launcher viewWithTag:1704];
    accent.frame = CGRectMake(leftX + 2.0 * scale, CGRectGetMaxY(_brand.frame) + 8.0 * scale, 72.0 * scale, 5.0 * scale);
    accent.layer.cornerRadius = 2.5 * scale;
    UILabel* subtitle = (UILabel*)[_launcher viewWithTag:1702];
    subtitle.font = [UIFont systemFontOfSize:MAX(9.0, 12.0 * scale) weight:UIFontWeightMedium];
    subtitle.frame = CGRectMake(leftX + 2.0 * scale, CGRectGetMaxY(accent.frame) + 7.0 * scale, leftW * 0.92, 18.0 * scale);
    // Memory-unlock badge (tap explains), under the subtitle.
    UILabel* mem = (UILabel*)[_launcher viewWithTag:1705];
    mem.textAlignment = NSTextAlignmentLeft;
    mem.font = [UIFont systemFontOfSize:MAX(8.0, 10.5 * scale) weight:UIFontWeightSemibold];
    mem.frame = CGRectMake(leftX + 2.0 * scale, CGRectGetMaxY(subtitle.frame) + 4.0 * scale, leftW * 0.92, 16.0 * scale);
    UILabel* version = (UILabel*)[_launcher viewWithTag:1703];
    version.font = [UIFont systemFontOfSize:MAX(8.0, 10.0 * scale) weight:UIFontWeightMedium];
    version.frame = CGRectMake(leftX, h - edgeBottom - 18.0 * scale, leftW, 16.0 * scale);
    // "by JOJOMORTAL" right after the version line, in the accent colour.
    UILabel* credit = (UILabel*)[_launcher viewWithTag:1706];
    credit.font = [UIFont systemFontOfSize:MAX(8.0, 10.0 * scale) weight:UIFontWeightBold];
    const CGFloat versionW = MIN(leftW, ceil([version sizeThatFits:CGSizeMake(leftW, 16.0 * scale)].width));
    credit.frame = CGRectMake(leftX + versionW + 8.0 * scale, version.frame.origin.y,
                              MAX(0.0, leftW - versionW - 8.0 * scale), 16.0 * scale);

    const CGFloat playW = MIN(250.0 * scale, leftW * 0.62);
    const CGFloat playH = (compact ? 46.0 : 54.0) * scale;
    const CGFloat playY = MAX(CGRectGetMaxY(subtitle.frame) + 22.0 * scale, h * 0.42);
    _playButton.frame = CGRectMake(leftX, playY, playW, playH);
    _playButton.titleLabel.font = [UIFont systemFontOfSize:MAX(15.0, 20.0 * scale) weight:UIFontWeightHeavy];
    _playButton.layer.cornerRadius = 14.0 * scale;

    // The menu sits under PLAY, or takes its place while PLAY is hidden (no game installed yet).
    const CGFloat menuGap = 9.0 * scale;
    const CGFloat menuH = (compact ? 34.0 : 38.0) * scale;
    const CGFloat menuW = MIN(112.0 * scale, (leftW - 14.0 * scale - menuGap * 3.0) / 4.0);
    const CGFloat menuTop = _playButton.hidden ? playY : CGRectGetMaxY(_playButton.frame) + 12.0 * scale;
    NSArray<UIButton*>* menu = @[_settingsButton, _filesButton, _aboutButton, _bugReportButton,
                                 _updateButton, _patchStoreButton, _saveButton, _keyButton];
    for (NSUInteger i = 0; i < menu.count; i++) {
        // Two rows: settings, files, about, bug; then update, patches, saves, key.
        const NSUInteger col = i % 4, row = i / 4;
        menu[i].frame = CGRectMake(leftX + (menuW + menuGap) * col, menuTop + (menuH + menuGap) * row, menuW, menuH);
        menu[i].titleLabel.font = [UIFont systemFontOfSize:MAX(10.0, 12.0 * scale) weight:UIFontWeightSemibold];
        menu[i].titleLabel.adjustsFontSizeToFitWidth = YES;
        menu[i].titleLabel.minimumScaleFactor = 0.7;
        menu[i].layer.cornerRadius = 11.0 * scale;
    }

    const CGFloat panelTop = edgeTop + 22.0 * scale;
    const CGFloat panelH = MAX(150.0 * scale, h - panelTop - MAX(20.0 * scale, edgeBottom + 12.0 * scale));
    _downloadPanel.frame = CGRectMake(w - edgeRight - panelW, panelTop, panelW, panelH);
    _downloadPanel.layer.cornerRadius = 18.0 * scale;

    const CGFloat pad = (compact ? 9.0 : 13.0) * scale;
    const CGFloat innerW = MAX(1.0, panelW - pad * 2.0);
    const CGFloat titleH = (compact ? 20.0 : 25.0) * scale;
    ((UILabel*)[_downloadPanel viewWithTag:1710]).font =
        [UIFont systemFontOfSize:MAX(11.0, 17.0 * scale) weight:UIFontWeightBold];
    ((UILabel*)[_downloadPanel viewWithTag:1710]).frame =
        CGRectMake(pad, 7.0 * scale, innerW, titleH);
    _downloadInfo.font = [UIFont systemFontOfSize:MAX(8.0, 11.0 * scale) weight:UIFontWeightMedium];
    _downloadInfo.frame = CGRectMake(pad, 7.0 * scale + titleH, innerW,
                                     (compact ? 25.0 : 32.0) * scale);

    const CGFloat controlH = (compact ? 28.0 : 34.0) * scale;
    const CGFloat controlsY = MAX(panelH - controlH - 7.0 * scale, panelH * 0.72);
    const CGFloat controlGap = 6.0 * scale;
    const CGFloat controlW = MAX(42.0 * scale, (innerW * 0.48 - controlGap * 2.0) / 3.0);
    _pauseButton.frame = CGRectMake(pad + innerW - (controlW * 3.0 + controlGap * 2.0),
                                    controlsY, controlW, controlH);
    _resumeButton.frame = CGRectMake(CGRectGetMaxX(_pauseButton.frame) + controlGap,
                                     controlsY, controlW, controlH);
    _cancelButton.frame = CGRectMake(CGRectGetMaxX(_resumeButton.frame) + controlGap,
                                     controlsY, controlW, controlH);

    // Keep the game-state/download status on its own row ABOVE the download
    // buttons. A fixed one-line row prevents ready/not-found text from colliding
    // with download progress or controls on compact landscape screens.
    _status.font = [UIFont systemFontOfSize:MAX(8.0, 11.0 * scale) weight:UIFontWeightMedium];
    const CGFloat statusY = 7.0 * scale + titleH + (compact ? 25.0 : 32.0) * scale + 3.0 * scale;
    const CGFloat statusH = 20.0 * scale;
    const CGFloat actionY = statusY + statusH + 5.0 * scale;
    _status.frame = CGRectMake(pad, statusY, innerW, statusH);
    _status.numberOfLines = 1;
    _downloadStatus.frame = CGRectMake(pad, controlsY - 38.0 * scale, innerW, 18.0 * scale);

    const CGFloat actionH = (compact ? 34.0 : 42.0) * scale;
    const CGFloat actionGap = 7.0 * scale;
    const CGFloat actionW = (innerW - actionGap * 2.0) / 3.0;
    _downloadMainButton.frame = CGRectMake(pad, actionY, actionW, actionH);
    _downloadURLButton.frame = CGRectMake(pad + actionW + actionGap, actionY, actionW, actionH);
    _downloadBackupButton.frame = CGRectMake(pad + (actionW + actionGap) * 2.0, actionY, actionW, actionH);
    _downloadMainButton.titleLabel.font = [UIFont systemFontOfSize:MAX(9.0, 14.0 * scale)
                                                              weight:UIFontWeightBold];
    _downloadURLButton.titleLabel.font = [UIFont systemFontOfSize:MAX(8.0, 12.0 * scale)
                                                             weight:UIFontWeightSemibold];
    _downloadBackupButton.titleLabel.font = [UIFont systemFontOfSize:MAX(8.0, 12.0 * scale)
                                                               weight:UIFontWeightSemibold];
    // A thicker bar than UIProgressView's hairline: its height is fixed, so
    // it is laid out plain and then stretched about its centre.
    _downloadProgress.transform = CGAffineTransformIdentity;
    _downloadProgress.frame = CGRectMake(pad, controlsY - 12.0 * scale, innerW, 4.0 * scale);
    _downloadProgress.transform = CGAffineTransformMakeScale(1.0, 3.0);
    _downloadProgress.layer.cornerRadius = 2.0 * scale;
    _downloadProgress.clipsToBounds = YES;

    // Keep the three download controls as the topmost hit targets in their row.
    // This avoids decorative/status subviews intercepting taps after relayout.
    for (UIButton *button in @[_downloadMainButton, _downloadURLButton, _downloadBackupButton]) {
        button.userInteractionEnabled = YES;
        button.exclusiveTouch = YES;
        if (!g_installing.load() && !_downloadManager.isRunning && !_downloadManager.isPaused)
            button.enabled = YES;
        [_downloadPanel bringSubviewToFront:button];
    }

    // The status rows fill the space the (hidden) download links used.
    UILabel* statusRows = (UILabel*)[_downloadPanel viewWithTag:1720];
    statusRows.frame = CGRectMake(pad, actionY, innerW, MAX(1.0, controlsY - 40.0 * scale - actionY));
    [self refreshStatusRows:statusRows width:innerW scale:scale];

    // Not installed: the panel is the install page and the left column shows the steps.
    const BOOL installed = !_playButton.hidden;
    const BOOL busy = g_installing.load() || g_importingDisc.load() || _downloadManager.isRunning || _downloadManager.isPaused;
    ((UILabel*)[_downloadPanel viewWithTag:1710]).text = installed ? @"Status do Jogo" : @"Status do Jogo";
    _downloadInfo.text = installed ? @"Sua própria ISO pelo app Arquivos"
                                   : @"ISO única ou dividida em partes (ex.: Game18-1…5)";
    statusRows.hidden = !installed;
    {
        UILabel* orLabel = (UILabel*)[_downloadPanel viewWithTag:1721];
        UILabel* linkHint = (UILabel*)[_downloadPanel viewWithTag:1722];
        for (UIView* v in @[_pickISOButton, orLabel, _linkField, _linkGoButton, linkHint, _airdropButton])
        {
            v.hidden = installed;
            if ([v isKindOfClass:UIControl.class]) ((UIControl*)v).enabled = !busy;
            v.alpha = busy ? 0.45 : 1.0;
        }
        const CGFloat rowH = (compact ? 34.0 : 40.0) * scale;
        CGFloat y = actionY;
        _pickISOButton.frame = CGRectMake(pad, y, innerW, rowH + 6.0 * scale);
        _pickISOButton.titleLabel.font = [UIFont systemFontOfSize:MAX(12.0, 15.0 * scale) weight:UIFontWeightHeavy];
        _pickISOButton.layer.cornerRadius = 12.0 * scale;
        y = CGRectGetMaxY(_pickISOButton.frame) + 8.0 * scale;
        orLabel.font = [UIFont systemFontOfSize:MAX(9.0, 11.0 * scale) weight:UIFontWeightSemibold];
        orLabel.frame = CGRectMake(pad, y, innerW, 15.0 * scale);
        y = CGRectGetMaxY(orLabel.frame) + 5.0 * scale;
        const CGFloat goW = 84.0 * scale;
        _linkField.frame = CGRectMake(pad, y, innerW - goW - 7.0 * scale, rowH);
        _linkField.font = [UIFont systemFontOfSize:MAX(10.0, 12.0 * scale)];
        _linkGoButton.frame = CGRectMake(pad + innerW - goW, y, goW, rowH);
        _linkGoButton.titleLabel.font = [UIFont systemFontOfSize:MAX(10.0, 13.0 * scale) weight:UIFontWeightBold];
        y = CGRectGetMaxY(_linkField.frame) + 4.0 * scale;
        linkHint.font = [UIFont systemFontOfSize:MAX(8.0, 10.0 * scale)];
        linkHint.frame = CGRectMake(pad, y, innerW, 14.0 * scale);
        y = CGRectGetMaxY(linkHint.frame) + 8.0 * scale;
        _airdropButton.frame = CGRectMake(pad, y, innerW, rowH - 4.0 * scale);
        _airdropButton.titleLabel.font = [UIFont systemFontOfSize:MAX(9.0, 11.5 * scale) weight:UIFontWeightSemibold];
        _airdropButton.titleLabel.adjustsFontSizeToFitWidth = YES;
        _airdropButton.layer.cornerRadius = 10.0 * scale;
    }
    UILabel* steps = (UILabel*)[_launcher viewWithTag:1730];
    steps.hidden = installed;
    if (!installed)
    {
        const CGFloat stepsTop = CGRectGetMaxY(((UILabel*)[_launcher viewWithTag:1702]).frame) + 18.0 * scale;
        steps.frame = CGRectMake(CGRectGetMinX(_playButton.frame), stepsTop, CGRectGetWidth(_playButton.frame) * 1.3,
                                 MAX(1.0, CGRectGetMinY(_settingsButton.frame) - stepsTop - 8.0 * scale));
        const BOOL found = !FindDiscImage().empty();
        const int active = g_installing.load() ? 3 : (found || g_importingDisc.load()) ? 2 : 1;
        NSArray<NSString*>* names = @[@"Obter arquivo do jogo", @"Verificar default.xex", @"Extrair arquivos do jogo", @"Pronto para jogar"];
        NSMutableAttributedString* text = [NSMutableAttributedString new];
        NSMutableParagraphStyle* para = [NSMutableParagraphStyle new];
        para.paragraphSpacing = 8.0 * scale;
        UIFont* font = [UIFont systemFontOfSize:MAX(11.0, 13.5 * scale) weight:UIFontWeightSemibold];
        for (NSUInteger i = 0; i < names.count; i++)
        {
            const int n = int(i) + 1;
            const BOOL done = n < active, now = n == active;
            NSString* mark = done ? @"✓" : now ? @"●" : @"○";
            if (text.length) [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"]];
            [text appendAttributedString:[[NSAttributedString alloc]
                initWithString:[NSString stringWithFormat:@"%@  %d. %@", mark, n, names[i]]
                attributes:@{NSFontAttributeName: font,
                             NSForegroundColorAttributeName: (done || now) ? (done ? PESLime() : UIColor.whiteColor)
                                                                          : [UIColor colorWithWhite:1 alpha:0.45]}]];
        }
        [text addAttribute:NSParagraphStyleAttributeName value:para range:NSMakeRange(0, text.length)];
        if (![steps.attributedText isEqualToAttributedString:text]) steps.attributedText = text;
    }

    _chooseISO.frame = CGRectZero;
    _modsButton.frame = CGRectZero;
}

// One line per check, value right-aligned: xex, CPKs, saves, picture, controller.
- (void)refreshStatusRows:(UILabel*)label width:(CGFloat)width scale:(CGFloat)scale
{
    if (!label) return;
    // Layout runs often (settings, rotation, polls): rebuild the rows at most once a second,
    // and only replace the text when it changed, so the card does not redraw for nothing.
    static CFAbsoluteTime last = 0;
    static CGFloat lastWidth = 0;
    const CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
    if (t - last < 1.0 && width == lastWidth && label.attributedText.length) return;
    last = t; lastWidth = width;
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* root = [NSString stringWithUTF8String:g_gameFolder.c_str()];
    NSUInteger cpk = 0; BOOL hasXex = NO;
    for (NSString* name in [fm contentsOfDirectoryAtPath:root error:nil] ?: @[]) {
        NSString* lower = name.lowercaseString;
        if ([lower hasSuffix:@".cpk"]) cpk++;
        if ([lower isEqualToString:@"default.xex"]) hasXex = YES;
    }
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    BOOL hasSaves = [[fm contentsOfDirectoryAtPath:[docs stringByAppendingPathComponent:@"saves"] error:nil] count] > 0;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    NSString* res = [d stringForKey:@"resolution"] ?: @"native";
    NSString* resName = [res isEqualToString:@"sharp"] ? @"Sharp 720p+FSR" : [res isEqualToString:@"performance"] ? @"Economia 540p" : @"Native 720p";
    NSString* rate = [d stringForKey:@"framerate"] ?: @"60";
    const BOOL pad = GCController.controllers.count > 0;
    const BOOL hasKey = PESHasValidKey(nil, nil);

    UIColor* lime = PESLime();
    UIColor* plain = [UIColor colorWithWhite:0.92 alpha:1];
    UIColor* dim = [UIColor colorWithRed:0.74 green:0.80 blue:0.87 alpha:1];
    NSArray* rows = @[
        @[@"default.xex", hasXex ? @"✓ Encontrado" : @"Não encontrado", hasXex ? lime : dim],
        @[@"Arquivos CPK", cpk ? [NSString stringWithFormat:@"%lu arquivos", (unsigned long)cpk] : @"Não encontrado", cpk ? lime : dim],
        @[@"Saves", hasSaves ? @"Com save" : @"Nenhum", hasSaves ? lime : dim],
        @[@"Resolução", [NSString stringWithFormat:@"%@ · %@ fps", resName, rate], plain],
        @[@"Controle", pad ? @"Conectado" : @"Desconectado", pad ? lime : dim],
        @[@"Chave", hasKey ? @"✓ Ativada" : @"Nenhum", hasKey ? lime : dim],
    ];
    NSMutableParagraphStyle* para = [NSMutableParagraphStyle new];
    para.tabStops = @[[[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentRight location:width options:@{}]];
    para.paragraphSpacing = 9.0 * scale;
    UIFont* font = [UIFont systemFontOfSize:MAX(10.0, 12.5 * scale) weight:UIFontWeightMedium];
    UIFont* bold = [UIFont systemFontOfSize:MAX(10.0, 12.5 * scale) weight:UIFontWeightBold];
    NSMutableAttributedString* text = [NSMutableAttributedString new];
    for (NSArray* row in rows) {
        if (text.length) [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"]];
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:[row[0] stringByAppendingString:@"\t"]
            attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: plain}]];
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:row[1]
            attributes:@{NSFontAttributeName: bold, NSForegroundColorAttributeName: row[2]}]];
    }
    [text addAttribute:NSParagraphStyleAttributeName value:para range:NSMakeRange(0, text.length)];
    if (![label.attributedText isEqualToAttributedString:text]) label.attributedText = text;
}

- (void)downloadOwnLink
{
    [_linkField resignFirstResponder];
    NSString* text = [_linkField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURL* url = text.length ? [NSURL URLWithString:text] : nil;
    if (!url || ![url.scheme.lowercaseString isEqualToString:@"https"]) {
        _status.text = @"Insira um link https:// do seu arquivo de backup";
        _status.hidden = NO;
        return;
    }
    [NSUserDefaults.standardUserDefaults setObject:text forKey:@"own_game_link"];
    [self openDownloadPopup:url];
}

- (BOOL)textFieldShouldReturn:(UITextField*)textField
{
    if (textField == _linkField) [self downloadOwnLink];
    return NO;
}

- (void)showTransferHelp
{
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Transferir jogo do PC"
        message:@"Mac: Abra o Finder, selecione o iPhone → aba Arquivos → arraste a ISO para a pasta PES2018\n\n"
                @"AirDrop: Envie para o iPhone e salve em Arquivos → No Meu iPhone → PES2018\n\n"
                @"Windows: Use Dispositivos Apple / iTunes → Compartilhamento de Arquivos → PES2018\n\n"
                @"Depois reinicie o app para detectar e instalar automaticamente"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Entendi" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)styleGlassButton:(UIButton*)button
{
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    button.layer.cornerRadius = 11;
    button.layer.borderWidth = 1;
    button.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.22].CGColor;
    button.layer.shadowOpacity = 0;
    button.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    button.adjustsImageWhenHighlighted = NO;
}

- (void)stylePlayButton:(UIButton*)button
{
    [button setTitleColor:[UIColor colorWithRed:0.0 green:0.40 blue:0.13 alpha:1] forState:UIControlStateNormal];
    button.backgroundColor = PESLime();
    button.layer.cornerRadius = 14;
    button.layer.borderWidth = 0;
    button.layer.shadowColor = PESLime().CGColor;
    button.layer.shadowOpacity = 0.45;
    button.layer.shadowRadius = 15;
    button.layer.shadowOffset = CGSizeZero;
    button.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightHeavy];
    button.adjustsImageWhenHighlighted = NO;
}
- (void)launcherButtonDown:(UIButton*)button
{
    [UIView animateWithDuration:0.09 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        button.transform = CGAffineTransformMakeScale(0.975, 0.94);
        button.alpha = 0.82;
    } completion:nil];
}

- (void)launcherButtonUp:(UIButton*)button
{
    [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.52 initialSpringVelocity:0.7 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        button.transform = CGAffineTransformIdentity;
        button.alpha = 1.0;
    } completion:nil];
}

// A 4 GB phone without the increased-memory-limit entitlement is given only
// ~57% of its RAM; with it (or on a bigger phone), noticeably more. We judge
// "unlocked / enough" from the share of RAM iOS actually allows this app --
// which is also what decides whether it survives the match-end memory spike --
// so there is no need to read the signed entitlement (which would pull in the
// Security framework and force a cold rebuild).
- (BOOL)memoryIsUnlocked
{
    const uint32_t allowedMB = android::perf::AvailableMemoryMB();
    const uint32_t totalMB = android::perf::TotalMemoryMB();
    if (allowedMB >= 3500) return YES;                       // plenty on its own
    return totalMB > 0 && allowedMB * 100u >= totalMB * 68u; // >=68% of RAM = entitlement granted
}

- (void)refreshMemoryBadge:(UILabel*)mem
{
    if (!mem) mem = (UILabel*)[_launcher viewWithTag:1705];
    if (!mem) return;
    const uint32_t allowedMB = android::perf::AvailableMemoryMB();
    const uint32_t totalMB = android::perf::TotalMemoryMB();
    if ([self memoryIsUnlocked])
    {
        mem.text = [NSString stringWithFormat:@"🔓 RAM liberada · %u MB", allowedMB];
        mem.textColor = [UIColor colorWithRed:0.35 green:1.0 blue:0.55 alpha:0.95];
    }
    else
    {
        mem.text = [NSString stringWithFormat:@"🔒 RAM limitada (risco de fechar) · %u/%u MB · Toque", allowedMB, totalMB];
        mem.textColor = [UIColor colorWithRed:1.0 green:0.72 blue:0.25 alpha:0.98];
    }
}

- (void)showMemoryInfo
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    const uint32_t allowedMB = android::perf::AvailableMemoryMB();
    const uint32_t totalMB = android::perf::TotalMemoryMB();
    const BOOL ok = [self memoryIsUnlocked];
    NSString* head = ok ? @"✓ Memória pronta para uso"
                        : @"⚠ O app recebeu menos memória que o ideal";
    NSString* body = [NSString stringWithFormat:
        @"%@\n\nAparelho: %u MB RAM · Disponível ao app: %u MB\n\n"
         "Com pouca RAM (4GB), pode fechar ao fim da partida. Instale usando "
         "AltStore Classic 2.2+, SideStore ou ESign com entitlement de memória extra "
         "(increased memory limit) para liberar mais RAM",
        head, totalMB, allowedMB];
    UIAlertController* a = [UIAlertController alertControllerWithTitle:@"Status da Memória"
        message:body preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)styleLauncherButton:(UIButton*)button primary:(BOOL)primary
{
    if (primary) [self stylePlayButton:button]; else [self styleGlassButton:button];
}

// --- Launcher background music ----------------------------------------------
// The first song in Documents/Music (PES2017/Music in Files: mp3, m4a, aac,
// wav), looped quietly while the launcher is up; it fades out when the game
// starts. Nothing is bundled: the player brings the song. Setting launcher_music.
- (NSURL*)launcherSongURL
{
    NSURL* docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL* folder = [docs URLByAppendingPathComponent:@"Music" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL* readme = [folder URLByAppendingPathComponent:@"README.txt"];
    if (![NSFileManager.defaultManager fileExistsAtPath:readme.path])
        [@"Coloque músicas (.mp3 .m4a .aac .wav) nesta pasta para tocar no menu\n"
          "Put a song (.mp3 .m4a .aac .wav) here to play it behind the launcher (the first by name).\n"
            writeToURL:readme atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSArray<NSURL*>* items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folder
        includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    NSArray<NSURL*>* sorted = [items sortedArrayUsingComparator:^NSComparisonResult(NSURL* a, NSURL* b) {
        return [a.lastPathComponent localizedStandardCompare:b.lastPathComponent];
    }];
    for (NSURL* url in sorted)
    {
        NSString* ext = url.pathExtension.lowercaseString;
        if ([@[@"mp3", @"m4a", @"aac", @"wav", @"caf", @"aiff"] containsObject:ext]) return url;
    }
    return nil;
}

- (void)startLauncherMusic
{
    if (g_started.load() || _launcherMusic.playing) return;
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    if ([d objectForKey:@"launcher_music"] && ![d boolForKey:@"launcher_music"]) return;
    NSURL* song = [self launcherSongURL];
    if (!song) return;
    // Ambient: mixes with other apps and follows the silent switch.
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryAmbient error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    NSError* error = nil;
    _launcherMusic = [[AVAudioPlayer alloc] initWithContentsOfURL:song error:&error];
    if (!_launcherMusic) { LOGW("ios: launcher music %s: %s", song.lastPathComponent.UTF8String, error.localizedDescription.UTF8String ?: "?"); return; }
    _launcherMusic.numberOfLoops = -1;
    _launcherMusic.volume = 0.0f;
    [_launcherMusic play];
    [_launcherMusic setVolume:0.5f fadeDuration:1.5];
    LOGI("ios: launcher music %s", song.lastPathComponent.UTF8String);
}

- (void)stopLauncherMusic
{
    AVAudioPlayer* player = _launcherMusic;
    _launcherMusic = nil;
    if (!player.playing) return;
    [player setVolume:0.0f fadeDuration:0.6];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [player stop];
    });
}

- (void)launcherMusicSettingChanged
{
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
        const BOOL on = ![d objectForKey:@"launcher_music"] || [d boolForKey:@"launcher_music"];
        if (!on) [self stopLauncherMusic];
        else if (!g_started.load()) [self startLauncherMusic];
    });
}

- (void)playGame
{
    if (g_installing.load() || g_started.load()) return;
    if (g_repairingPatches.load())
    {
        // Patch archives are still being unpacked; starting now would read a
        // container as a .cpk and hang. Remember the intent and start when done.
        _playRequested = true;
        std::lock_guard lock(g_repairLock);
        _status.hidden = NO;
        _status.text = [NSString stringWithUTF8String:(g_repairText + " · Aguarde um momento").c_str()];
        [_downloadPanel bringSubviewToFront:_status];
        return;
    }
    NSString* why = nil, * expires = nil;
    if (!PESHasValidKeyAt(nil, &why, nil, &expires)) { [self askForKey:why]; return; }
    if (![expires isEqualToString:@"never"] && !_keyTimeChecked) {
        // A key with an expiry date is judged by the network's time, not the phone's.
        _status.text = @"🔑 Verificando ativação...";
        _status.hidden = NO;
        PESNetworkTime(^(NSDate* now) {
            NSString* reason = nil;
            if (!now) {
                self->_status.text = @"Conecte-se à internet antes de jogar";
            } else if (!PESHasValidKeyAt(nil, &reason, now, nil)) {
                [self askForKey:reason];
            } else {
                self->_keyTimeChecked = true;
                [self playGame];
            }
        });
        return;
    }
    _keyTimeChecked = false;
    _playRequested = true;
    ApplyUserSettings(); // Apply the latest launcher choices before the renderer starts.
    [self startWhenFilesAreThere];
}

// --- Patch store: download a patch and install it through the normal import
// path (install::ImportPatches on the Inbox, then RepairModPackages to unpack
// any CON-wrapped archives). Reuses PESDownloadManager. Entries are the patches
// confirmed to load on device; the 2019/2020 pack is held back until its loader
// hang is fixed. ---
// The patch, save and update lists live in the public repository's store/
// folder, so new entries need no new build. The last good copy of each list is
// kept, so the store still opens offline.
static NSString* const kStoreBase = @"https://raw.githubusercontent.com/jamesmith97/pes2018-ios/main/store/";

- (void)fetchStoreList:(NSString*)file then:(void (^)(NSArray<NSDictionary*>* list))done
{
    NSString* cacheKey = [@"store_cache_" stringByAppendingString:file];
    NSURL* url = [NSURL URLWithString:[kStoreBase stringByAppendingString:file]];
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.timeoutIntervalForRequest = 10.0;
    [[[NSURLSession sessionWithConfiguration:cfg] dataTaskWithURL:url
        completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            NSArray* list = nil;
            const NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse*)response).statusCode : 0;
            if (data && !error && status == 200) {
                id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([obj isKindOfClass:NSArray.class]) list = obj;
                else if ([obj isKindOfClass:NSDictionary.class] && [obj[@"items"] isKindOfClass:NSArray.class]) list = obj[@"items"];
            }
            NSMutableArray<NSDictionary*>* clean = [NSMutableArray array];
            for (id item in list ?: @[]) {
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSDictionary* d = item;
                const BOOL hasURL = [d[@"url"] isKindOfClass:NSString.class] && [d[@"url"] hasPrefix:@"https://"];
                const BOOL hasFiles = [d[@"files"] isKindOfClass:NSArray.class] && [d[@"files"] count] > 0;
                if ([d[@"id"] isKindOfClass:NSString.class] && [d[@"name"] isKindOfClass:NSString.class] && (hasURL || hasFiles))
                    [clean addObject:d];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
                if (list) [ud setObject:[NSJSONSerialization dataWithJSONObject:clean options:0 error:nil] forKey:cacheKey];
                NSArray* out = clean;
                if (!list) {
                    NSData* cached = [ud dataForKey:cacheKey];
                    id old = cached ? [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil] : nil;
                    out = [old isKindOfClass:NSArray.class] ? old : @[];
                }
                done(out);
            });
        }] resume];
}

- (NSArray<NSDictionary*>*)patchCatalog
{
    return _storePatches ?: @[];
}

- (void)patchAlert:(NSString*)title message:(NSString*)msg
{
    UIAlertController* a = [UIAlertController alertControllerWithTitle:title message:msg
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// --- Save files: pick an option file (EDIT00000000, a CON package, or a .zip
// holding one) in Files and install it into saves/ right away, through the same
// import the Inbox uses (install::ImportPatches files it by name or by package).
- (void)chooseSaves
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    if (g_started.load()) {
        [self patchAlert:@"Jogo em execução" message:@"Feche o jogo completamente e reabra o app antes de instalar o save"];
        return;
    }
    if (_downloadManager.isRunning || g_installing.load()) {
        [self patchAlert:@"Outro download em andamento" message:@"Aguarde o download ou instalação atual terminar"];
        return;
    }
    _pickingSaves = true;
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.data", @"public.item"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)installPickedSaves:(NSArray<NSURL*>*)urls
{
    std::filesystem::path ext = std::filesystem::path(g_modsFolder).parent_path();
    // A scratch inbox of its own, so nothing else waiting in PatchInbox or Inbox
    // is swept in with the save.
    std::filesystem::path inbox = ext / "SaveInbox";
    std::filesystem::path savesP = ext / "saves";
    std::error_code ec;
    std::filesystem::create_directories(inbox, ec);
    std::filesystem::create_directories(savesP, ec);
    NSFileManager* fm = NSFileManager.defaultManager;
    NSUInteger copied = 0;
    for (NSURL* url in urls) {
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSString* dest = [NSString stringWithUTF8String:(inbox / url.lastPathComponent.UTF8String).c_str()];
        [fm removeItemAtPath:dest error:nil];
        NSError* err = nil;
        if ([fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:dest] error:&err]) copied++;
        else LOGW("ios: could not copy save %s: %s", url.lastPathComponent.UTF8String,
                  err.localizedDescription.UTF8String);
        if (scoped) [url stopAccessingSecurityScopedResource];
    }
    if (!copied) { [self patchAlert:@"Falha na instalação" message:@"Não foi possível copiar o arquivo selecionado"]; return; }

    UIAlertController* inst = [UIAlertController alertControllerWithTitle:@"Instalando arquivo de save…"
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:inst animated:YES completion:nil];
    const std::string inboxS = inbox.string(), modsS = g_modsFolder, savesS = savesP.string();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        std::string report;
        install::PatchFolders folders{ inboxS, modsS, savesS };
        const int imported = install::ImportPatches(folders, report);
        LOGI("saves: imported %d; report:\n%s", imported, report.c_str());
        // What went where, one line per save folder written.
        std::string saved, other;
        size_t at = 0;
        while (at < report.size()) {
            size_t end = report.find('\n', at);
            if (end == std::string::npos) end = report.size();
            const std::string line = report.substr(at, end - at);
            at = end + 1;
            const size_t s = line.find("saves/");
            if (s == std::string::npos || line.find(".bak") != std::string::npos) {
                if (const size_t m = line.find("mods/"); m != std::string::npos)
                    other += line.substr(m, line.find(' ', m) - m) + "\n";
                continue;
            }
            std::string where = line.substr(s);
            if (const size_t sp = where.find(' '); sp != std::string::npos) where.resize(sp);
            if (saved.find(where) == std::string::npos) saved += where + "\n";
        }
        NSString* savedN = [NSString stringWithUTF8String:saved.c_str()] ?: @"";
        NSString* otherN = [NSString stringWithUTF8String:other.c_str()] ?: @"";
        NSString* reportN = [NSString stringWithUTF8String:report.substr(0, 600).c_str()] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            [inst dismissViewControllerAnimated:YES completion:^{
                if (savedN.length) {
                    NSString* msg = [NSString stringWithFormat:@"%@\nSave anterior (se houver) salvo como .bak\nJá pode abrir o jogo", savedN];
                    if (otherN.length) msg = [msg stringByAppendingFormat:@"\n\nOutros arquivos movidos para Mods:\n%@", otherN];
                    if ([reportN containsString:@"cut short"])
                        msg = [msg stringByAppendingString:@"\n\n⚠️ Arquivo de save incompleto. O app preencheu o restante, mas se der erro de save corrompido, use um arquivo íntegro"];
                    [self patchAlert:@"Arquivo de save instalado ✓" message:msg];
                } else if (imported > 0) {
                    [self patchAlert:@"Nenhum arquivo de save encontrado"
                        message:[NSString stringWithFormat:@"Arquivo movido para Mods:\n%@\nO save deve se chamar EDIT00000000 ou ser um pacote Xbox 360", otherN]];
                } else {
                    NSString* why = reportN.length ? reportN : @"Veja detalhes em PES2018/SaveInbox/imported.txt";
                    if ([reportN containsString:@"cut short"])
                        why = [@"Arquivo incompleto (download ou cópia interrompida). Tente baixar novamente\n\n" stringByAppendingString:reportN];
                    [self patchAlert:@"Falha na instalação" message:why];
                }
            }];
        });
    });
}

- (void)showPatchStore
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    if (_downloadManager.isRunning || g_installing.load()) {
        [self patchAlert:@"Outro download em andamento" message:@"Aguarde o download ou instalação atual terminar"];
        return;
    }
    [self fetchStoreList:@"patches.json" then:^(NSArray<NSDictionary*>* list) {
        self->_storePatches = list;
        [self presentPatchStore];
    }];
}

- (void)presentPatchStore
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    // Full-screen catalogue: long Thai patch names wrap instead of being cut off
    // by the narrow UIAlertController action sheet.
    UIViewController* page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    page.view.opaque = YES;
    page.view.backgroundColor = PESThemeBG();
    UIStackView* root = [UIStackView new];
    root.axis = UILayoutConstraintAxisVertical; root.spacing = 12; root.translatesAutoresizingMaskIntoConstraints = NO;
    [page.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.leadingAnchor constant:18],
        [root.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-18],
        [root.topAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.topAnchor constant:18],
        [root.bottomAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.bottomAnchor constant:-14]
    ]];
    UILabel* title = [UILabel new]; title.text = @"Loja de Patches";
    title.textColor = UIColor.whiteColor; title.font = [UIFont systemFontOfSize:25 weight:UIFontWeightBold];
    [root addArrangedSubview:title];
    UILabel* hint = [UILabel new]; hint.text = @"Escolha o patch desejado para baixar e instalar automaticamente";
    hint.textColor = [UIColor colorWithWhite:0.78 alpha:1]; hint.font = [UIFont systemFontOfSize:14];
    hint.numberOfLines = 0; [root addArrangedSubview:hint];
    UIScrollView* scroll = [UIScrollView new]; scroll.alwaysBounceVertical = YES; scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [root addArrangedSubview:scroll];
    UIStackView* rows = [UIStackView new]; rows.axis = UILayoutConstraintAxisVertical; rows.spacing = 10;
    rows.translatesAutoresizingMaskIntoConstraints = NO; [scroll addSubview:rows];
    [NSLayoutConstraint activateConstraints:@[
        [rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [rows.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];
    NSUserDefaults* ud = NSUserDefaults.standardUserDefaults;
    for (NSDictionary* patch in [self patchCatalog]) {
        NSString* key = [@"installed_patch_" stringByAppendingString:patch[@"id"]];
        BOOL installed = [ud boolForKey:key];
        NSString* prefix = installed ? @"✓  Instalado · Baixar novamente" : @"⬇  Baixar e instalar";
        NSString* text = [NSString stringWithFormat:@"%@\n%@\n%@", prefix, patch[@"name"], patch[@"desc"] ?: @""];
        UIButton* button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        button.titleLabel.numberOfLines = 0; button.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        button.contentEdgeInsets = UIEdgeInsetsMake(14, 16, 14, 16);
        button.backgroundColor = PESCardBG();
        button.layer.cornerRadius = 13; button.layer.borderWidth = 1;
        button.layer.borderColor = PESCardBorder().CGColor;
        [button setTitle:text forState:UIControlStateNormal]; [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [button addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
            [page dismissViewControllerAnimated:YES completion:^{ [self startPatchDownload:patch]; }];
        }] forControlEvents:UIControlEventTouchUpInside];
        [rows addArrangedSubview:button]; [button.heightAnchor constraintGreaterThanOrEqualToConstant:76].active = YES;
    }
    if ([self patchCatalog].count == 0) {
        UILabel* none = [UILabel new]; none.numberOfLines = 0;
        none.text = @"Nenhum patch disponível na loja no momento\nImporte manualmente em Arquivos › Importar MOD / PATCH";
        none.textColor = [UIColor colorWithWhite:0.78 alpha:1]; none.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        [rows addArrangedSubview:none];
    }
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"Fechar" forState:UIControlStateNormal]; [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    PESStyleClose(close); close.layer.cornerRadius = 11;
    [close.heightAnchor constraintEqualToConstant:48].active = YES;
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:close];
    [self presentViewController:page animated:YES completion:nil];
}

- (void)showSaveStore
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    [self fetchStoreList:@"saves.json" then:^(NSArray<NSDictionary*>* list) {
        self->_storeSaves = list;
        [self presentSaveStore];
    }];
}

- (void)presentSaveStore
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    if (g_started.load()) {
        [self patchAlert:@"Jogo em execução" message:@"Feche o jogo completamente e reabra o app antes de instalar o save"];
        return;
    }
    if (_downloadManager.isRunning || g_installing.load()) {
        [self patchAlert:@"Outro download em andamento" message:@"Aguarde o download ou instalação atual terminar"];
        return;
    }
    UIViewController* page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    page.view.opaque = YES;
    page.view.backgroundColor = PESThemeBG();
    UIStackView* root = [UIStackView new]; root.axis = UILayoutConstraintAxisVertical; root.spacing = 12;
    root.translatesAutoresizingMaskIntoConstraints = NO; [page.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.leadingAnchor constant:20],
        [root.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-20],
        [root.centerYAnchor constraintEqualToAnchor:page.view.centerYAnchor]
    ]];
    UILabel* title = [UILabel new]; title.text = @"Instalar Save / Option File";
    title.textColor = UIColor.whiteColor; title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    [root addArrangedSubview:title];
    UILabel* detail = [UILabel new]; detail.text = @"O Save / Option File será instalado automaticamente na pasta saves";
    detail.textColor = [UIColor colorWithWhite:0.78 alpha:1]; detail.font = [UIFont systemFontOfSize:14];
    detail.numberOfLines = 0; [root addArrangedSubview:detail];
    for (NSDictionary* savePatch in _storeSaves ?: @[]) {
        UIButton* download = [UIButton buttonWithType:UIButtonTypeSystem];
        download.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        download.contentEdgeInsets = UIEdgeInsetsMake(16, 16, 16, 16); download.titleLabel.numberOfLines = 0;
        download.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        [download setTitle:[NSString stringWithFormat:@"⬇  %@\n%@", savePatch[@"name"],
            [savePatch[@"desc"] isKindOfClass:NSString.class] ? savePatch[@"desc"] : @"Baixar e instalar automaticamente"] forState:UIControlStateNormal];
        [download setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        download.backgroundColor = PESCardBG(); download.layer.cornerRadius = 13;
        download.layer.borderWidth = 1; download.layer.borderColor = PESCardBorder().CGColor;
        [download.heightAnchor constraintGreaterThanOrEqualToConstant:76].active = YES;
        // Keep the original save file name (e.g. EDIT00000000): ImportPatches derives
        // the save slot from it and installs a raw file as saves/<name>/data.bin.
        [download addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
            [page dismissViewControllerAnimated:YES completion:^{ [self startPatchDownload:savePatch]; }];
        }] forControlEvents:UIControlEventTouchUpInside];
        [root addArrangedSubview:download];
    }
    if (!_storeSaves.count) {
        UILabel* none = [UILabel new]; none.numberOfLines = 0;
        none.text = @"Nenhum save na loja no momento · Selecione seu arquivo abaixo";
        none.textColor = [UIColor colorWithWhite:0.78 alpha:1]; none.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        [root addArrangedSubview:none];
    }
    UIButton* local = [UIButton buttonWithType:UIButtonTypeSystem];
    [local setTitle:@"Selecionar Save no Arquivos" forState:UIControlStateNormal];
    [local setTitleColor:UIColor.whiteColor forState:UIControlStateNormal]; local.backgroundColor = PESCardBG(); local.layer.borderWidth = 1; local.layer.borderColor = PESCardBorder().CGColor;
    local.layer.cornerRadius = 11; [local.heightAnchor constraintEqualToConstant:48].active = YES;
    [local addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:^{ [self chooseSaves]; }];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:local];
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"Fechar" forState:UIControlStateNormal]; [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [close.heightAnchor constraintEqualToConstant:44].active = YES;
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:close];
    [self presentViewController:page animated:YES completion:nil];
}

- (void)startPatchDownload:(NSDictionary*)p
{
    if ([p[@"files"] isKindOfClass:NSArray.class]) { [self startPatchFiles:p index:0]; return; }
    NSURL* url = [NSURL URLWithString:p[@"url"]];
    if (!url) { [self patchAlert:@"Link inválido" message:p[@"name"]]; return; }
    if (!_downloadManager) _downloadManager = [PESDownloadManager sharedManager];

    // The download folder (PatchInbox — iOS forbids the app writing Documents/Inbox).
    std::filesystem::path pinbox = std::filesystem::path(g_modsFolder).parent_path() / "PatchInbox";
    std::error_code ec; std::filesystem::create_directories(pinbox, ec);
    NSString* tmpPath = [NSString stringWithUTF8String:
        (pinbox / [NSString stringWithFormat:@"patch-%@.part", NSUUID.UUID.UUIDString].UTF8String).c_str()];

    auto cancel = std::make_shared<std::atomic<bool>>(false);
    UIAlertController* prog = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"Baixando\n%@", p[@"name"]]
        message:@"Iniciando download… (multi-conexão)" preferredStyle:UIAlertControllerStyleAlert];
    [prog addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel
        handler:^(UIAlertAction* _){ cancel->store(true); [self->_downloadManager cancel]; }]];
    [self presentViewController:prog animated:YES completion:nil];

    // Try the fast path first: up to 8 parallel range connections, which saturate
    // a per-connection-throttled host. If the server will not do ranges, fall
    // back to the plain single-stream download.
    __block CFAbsoluteTime lastT = CFAbsoluteTimeGetCurrent();
    __block uint64_t lastB = 0;
    NSDictionary* pc = p;
    // As many ranges as DownloadToFile opens for this host (remote_image.mm).
    NSString* streamHost = url.host.lowercaseString ?: @"";
    const int streams = ([streamHost isEqualToString:@"github.com"] ||
                         [streamHost hasSuffix:@".githubusercontent.com"]) ? 8 : 4;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        std::string why;
        bool ok = ios::remote::DownloadToFile(url, @{}, tmpPath, cancel.get(),
            ^(uint64_t received, uint64_t total) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!prog.presentingViewController) return;
                    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                    double dt = now - lastT;
                    double speed = dt > 0.3 ? double(received - lastB) / dt : 0;
                    if (dt > 0.3) { lastT = now; lastB = received; }
                    NSString* got = [NSByteCountFormatter stringFromByteCount:int64_t(received) countStyle:NSByteCountFormatterCountStyleFile];
                    NSString* tot = [NSByteCountFormatter stringFromByteCount:int64_t(total) countStyle:NSByteCountFormatterCountStyleFile];
                    double pct = total ? 100.0 * double(received) / double(total) : 0;
                    if (speed > 0)
                        prog.message = [NSString stringWithFormat:@"%.0f%% · %@ / %@ · %.1f MB/s (%d conexões)",
                            pct, got, tot, speed / 1048576.0, streams];
                    else
                        prog.message = [NSString stringWithFormat:@"%.0f%% · %@ / %@ (%d conexões)", pct, got, tot, streams];
                });
            }, why);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (cancel->load()) { [prog dismissViewControllerAnimated:YES completion:nil]; return; }
            if (ok) {
                NSString* finalPath = [self finalizePatchFile:tmpPath];
                [prog dismissViewControllerAnimated:YES completion:^{
                    [self installDownloadedPatch:pc fileURL:[NSURL fileURLWithPath:finalPath]];
                }];
            } else {
                LOGI("patch-store: parallel download fell back to single stream: %s", why.c_str());
                [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
                [prog dismissViewControllerAnimated:YES completion:^{
                    [self startPatchDownloadSingle:pc];
                }];
            }
        });
    });
}

// A patch made of several files (a big one: each .cpk is its own download, as
// hosts cap a file at 2 GB and the in-app unzip has no zip64). Catalog entry:
// @"files": @[ @{ @"name": @"Version Kits.cpk", @"url": @"https://..." }, ... ].
// Each lands in PatchInbox under its own name -- DpFileList.bin asks for the
// archives by name -- one after another. A file already there is a finished
// earlier download (the name is only given once a download completes), so an
// interrupted patch resumes with the next file. The import runs once at the end.
- (void)startPatchFiles:(NSDictionary*)p index:(NSUInteger)index
{
    NSArray<NSDictionary*>* files = p[@"files"];
    std::filesystem::path pinbox = std::filesystem::path(g_modsFolder).parent_path() / "PatchInbox";
    std::error_code ec; std::filesystem::create_directories(pinbox, ec);
    NSString* inboxPath = [NSString stringWithUTF8String:pinbox.c_str()];
    NSFileManager* fm = NSFileManager.defaultManager;
    while (index < files.count &&
           [fm fileExistsAtPath:[inboxPath stringByAppendingPathComponent:files[index][@"name"]]])
        index++;
    if (index >= files.count) {
        NSString* first = [inboxPath stringByAppendingPathComponent:files.firstObject[@"name"]];
        [self installDownloadedPatch:p fileURL:[NSURL fileURLWithPath:first]];
        return;
    }
    NSDictionary* f = files[index];
    NSURL* url = [NSURL URLWithString:f[@"url"]];
    NSString* name = f[@"name"];
    if (!url || name.length == 0 || [name containsString:@"/"]) {
        [self patchAlert:@"Link inválido" message:name ?: p[@"name"]];
        return;
    }
    if (!_downloadManager) _downloadManager = [PESDownloadManager sharedManager];
    NSString* finalPath = [inboxPath stringByAppendingPathComponent:name];
    NSString* tmpPath = [finalPath stringByAppendingString:@".part"];
    [fm removeItemAtPath:tmpPath error:nil];

    auto cancel = std::make_shared<std::atomic<bool>>(false);
    UIAlertController* prog = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"Baixando %@\nArquivo %lu/%lu · %@",
            p[@"name"], (unsigned long)(index + 1), (unsigned long)files.count, name]
        message:@"Iniciando download…" preferredStyle:UIAlertControllerStyleAlert];
    [prog addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel
        handler:^(UIAlertAction* _){ cancel->store(true); [self->_downloadManager cancel]; }]];
    [self presentViewController:prog animated:YES completion:nil];

    __block CFAbsoluteTime lastT = CFAbsoluteTimeGetCurrent();
    __block uint64_t lastB = 0;
    NSDictionary* pc = p;
    // As many ranges as DownloadToFile opens for this host (remote_image.mm).
    NSString* streamHost = url.host.lowercaseString ?: @"";
    const int streams = ([streamHost isEqualToString:@"github.com"] ||
                         [streamHost hasSuffix:@".githubusercontent.com"]) ? 8 : 4;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        std::string why;
        bool ok = ios::remote::DownloadToFile(url, @{}, tmpPath, cancel.get(),
            ^(uint64_t received, uint64_t total) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!prog.presentingViewController) return;
                    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                    double dt = now - lastT;
                    double speed = dt > 0.3 ? double(received - lastB) / dt : 0;
                    if (dt > 0.3) { lastT = now; lastB = received; }
                    NSString* got = [NSByteCountFormatter stringFromByteCount:int64_t(received) countStyle:NSByteCountFormatterCountStyleFile];
                    NSString* tot = [NSByteCountFormatter stringFromByteCount:int64_t(total) countStyle:NSByteCountFormatterCountStyleFile];
                    double pct = total ? 100.0 * double(received) / double(total) : 0;
                    prog.message = speed > 0
                        ? [NSString stringWithFormat:@"%.0f%% · %@ / %@ · %.1f MB/s (%d conexões)", pct, got, tot, speed / 1048576.0, streams]
                        : [NSString stringWithFormat:@"%.0f%% · %@ / %@ (%d conexões)", pct, got, tot, streams];
                });
            }, why);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (cancel->load()) {
                [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
                [prog dismissViewControllerAnimated:YES completion:nil];
                return;
            }
            NSError* mvErr = nil;
            bool done = ok;  // `ok` is captured by the block, so read-only here
            if (done) {
                [NSFileManager.defaultManager removeItemAtPath:finalPath error:nil];
                done = [NSFileManager.defaultManager moveItemAtPath:tmpPath toPath:finalPath error:&mvErr];
            }
            if (!done) {
                LOGW("patch-store: %s failed: %s", name.UTF8String, why.c_str());
                [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
                [prog dismissViewControllerAnimated:YES completion:^{
                    [self patchAlert:@"Falha no download"
                        message:[NSString stringWithFormat:@"%@\n%s\n\nToque para baixar novamente e continuar de onde parou",
                                 name, why.c_str()]];
                }];
                return;
            }
            [prog dismissViewControllerAnimated:YES completion:^{
                [self startPatchFiles:pc index:index + 1];
            }];
        });
    });
}

// The first 4 bytes decide the extension so the importer names it right; a zip
// is still detected by magic even if this leaves it, so a rename failure is safe.
- (NSString*)finalizePatchFile:(NSString*)tmpPath
{
    NSString* ext = @"bin";
    NSFileHandle* fh = [NSFileHandle fileHandleForReadingAtPath:tmpPath];
    NSData* head = [fh readDataOfLength:4];
    [fh closeFile];
    if (head.length == 4) {
        const unsigned char* m = (const unsigned char*)head.bytes;
        if (m[0]=='P'&&m[1]=='K'&&m[2]==3&&m[3]==4) ext=@"zip";
        else if ((m[0]=='C'&&m[1]=='O'&&m[2]=='N'&&m[3]==' ') ||
                 (m[0]=='L'&&m[1]=='I'&&m[2]=='V'&&m[3]=='E') ||
                 (m[0]=='P'&&m[1]=='I'&&m[2]=='R'&&m[3]=='S')) ext=@"con";
        else if (m[0]=='C'&&m[1]=='P'&&m[2]=='K'&&m[3]==' ') ext=@"cpk";
    }
    NSString* finalPath = [tmpPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:
        [NSString stringWithFormat:@"patch-%@.%@", NSUUID.UUID.UUIDString, ext]];
    [NSFileManager.defaultManager removeItemAtPath:finalPath error:nil];
    if (![NSFileManager.defaultManager moveItemAtPath:tmpPath toPath:finalPath error:nil]) return tmpPath;
    return finalPath;
}

- (void)startPatchDownloadSingle:(NSDictionary*)p
{
    NSURL* url = [NSURL URLWithString:p[@"url"]];
    if (!url) { [self patchAlert:@"Link inválido" message:p[@"name"]]; return; }
    if (!_downloadManager) _downloadManager = [PESDownloadManager sharedManager];

    UIAlertController* prog = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"Baixando\n%@", p[@"name"]]
        message:@"Iniciando download…" preferredStyle:UIAlertControllerStyleAlert];
    [prog addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel
        handler:^(UIAlertAction* _){ [self->_downloadManager cancel]; }]];
    [self presentViewController:prog animated:YES completion:nil];

    [_downloadManager startPatchURL:url progress:^(int64_t received, int64_t expected, double speed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!prog.presentingViewController) return;
            NSString* got = [NSByteCountFormatter stringFromByteCount:received countStyle:NSByteCountFormatterCountStyleFile];
            if (expected > 0) {
                double pct = 100.0 * double(received) / double(expected);
                NSString* tot = [NSByteCountFormatter stringFromByteCount:expected countStyle:NSByteCountFormatterCountStyleFile];
                prog.message = [NSString stringWithFormat:@"%.0f%% · %@ / %@ · %.1f MB/s",
                    pct, got, tot, speed / 1048576.0];
            } else {
                prog.message = [NSString stringWithFormat:@"%@ · %.1f MB/s", got, speed / 1048576.0];
            }
        });
    } completion:^(NSURL* fileURL, NSString* sha256, NSError* error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [prog dismissViewControllerAnimated:YES completion:^{
                if (error || !fileURL) {
                    [self patchAlert:@"Falha no download"
                        message:(error.localizedDescription ?: @"Arquivo baixado não encontrado")];
                    return;
                }
                [self installDownloadedPatch:p fileURL:fileURL];
            }];
        });
    }];
}

- (void)installDownloadedPatch:(NSDictionary*)p fileURL:(NSURL*)fileURL
{
    std::filesystem::path ext = std::filesystem::path(g_modsFolder).parent_path();
    // NOT "Inbox": iOS reserves Documents/Inbox and forbids the app from writing
    // there. download.mm patch mode lands the file in Documents/PatchInbox, so
    // import from the same app-owned folder.
    std::filesystem::path inbox = ext / "PatchInbox";
    std::filesystem::path savesP = ext / "saves";
    std::error_code ec; std::filesystem::create_directories(inbox, ec);

    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* inboxPath = [NSString stringWithUTF8String:inbox.c_str()];
    // The patch download already lands inside PatchInbox (download.mm patch mode),
    // so only move a file that came from somewhere else — never remove+move onto
    // itself, which would delete the download.
    if (![fileURL.path hasPrefix:[inboxPath stringByAppendingString:@"/"]]) {
        NSString* origName = fileURL.lastPathComponent;
        if (origName.length == 0 || [origName rangeOfString:@"."].location == NSNotFound)
            origName = [NSString stringWithFormat:@"%@.patch", p[@"id"]];   // import detects zip/CON by magic
        NSString* destPath = [NSString stringWithUTF8String:(inbox / origName.UTF8String).c_str()];
        [fm removeItemAtPath:destPath error:nil];
        NSError* mvErr = nil;
        if (![fm moveItemAtPath:fileURL.path toPath:destPath error:&mvErr])
            [fm copyItemAtPath:fileURL.path toPath:destPath error:&mvErr];
    }

    UIAlertController* inst = [UIAlertController alertControllerWithTitle:@"Extraindo e instalando patch…"
        message:p[@"name"] preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:inst animated:YES completion:nil];

    const std::string inboxS = inbox.string(), modsS = g_modsFolder, savesS = savesP.string();
    NSString* pid = p[@"id"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        std::string report;
        install::PatchFolders folders{ inboxS, modsS, savesS };
        int imported = install::ImportPatches(folders, report);
        LOGI("patch-store: imported %d; report:\n%s", imported, report.c_str());
        std::string repairReport;
        install::RepairModPackages(modsS, savesS, repairReport);
        // Several mods may each ship a DpFileList.bin: join them into one.
        install::MergeDpFileLists(modsS, repairReport);
        LOGI("patch-store: repair report:\n%s", repairReport.c_str());
        dispatch_async(dispatch_get_main_queue(), ^{
            [inst dismissViewControllerAnimated:YES completion:^{
                if (imported > 0) {
                    [NSUserDefaults.standardUserDefaults setBool:YES
                        forKey:[@"installed_patch_" stringByAppendingString:pid]];
                    [self patchAlert:@"Patch instalado com sucesso ✓"
                        message:@"Já pode abrir o jogo. Se estiver aberto, reinicie o app"];
                } else {
                    [self patchAlert:@"Falha na instalação"
                        message:@"O arquivo baixado não é um patch válido (tente novamente)"];
                }
            }];
        });
    });
}

- (void)showAbout
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    // What's new, newest first. Add a line here with every feature or fix
    // players can notice, under the version it ships in.
        NSString* message =
        @"PES 2018 Launcher v1.0.0 (PT-BR) · Native iOS Port\n"
        @"by JOJOMORTAL\n\n"
        @"SE INSCREVA NO CANAL JOJOMORTAL NO YOUTUBE!\n\n"
        @"v1.0.0 · Recursos\n"
        @"• Port nativo do PES 2018 (Xbox 360) para iOS\n"
        @"• Interface traduzida para Português (BR)\n"
        @"• Instalação direta de ISO pelo app Arquivos\n"
        @"• Suporte a ISO única ou dividida em partes\n"
        @"• Download integrado com pausa e retomada\n"
        @"• Transferência via AirDrop, Finder ou iTunes\n"
        @"• Importação de Mods (.cpk / .zip) e Saves\n"
        @"• HUD com FPS, RAM, Temperatura e Bateria\n"
        @"• Suporte a tela externa via HDMI e controles";
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Sobre o PES 2018"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"▶ Canal JOJOMORTAL no YouTube" style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
        NSURL* yt = [NSURL URLWithString:@"https://www.youtube.com/@jojomortal"];
        if (yt) [UIApplication.sharedApplication openURL:yt options:@{} completionHandler:nil];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Fechar" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)openJojomortalYouTube
{
    NSString* link = [@"https://youtube.com/" stringByAppendingString:@"playlist?list=PLcKlu--ei6W0&si=B7PlCM30-Pt5oKK8"];
    NSURL* url = [NSURL URLWithString:link];
    if (url) [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

- (void)showBugReport
{
    NSURL* url = [NSURL URLWithString:@"https://forms.gle/YtxskdnsfgXaP5dC7"];
    if (url) [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

- (void)openDiscordCommunity
{
    NSURL* url = [NSURL URLWithString:@"https://discord.gg/mgdzhVtR"];
    if (url) [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

- (void)pauseGameDownload
{
    if (!_downloadManager || !_downloadManager.isRunning || _downloadManager.isPaused) {
        _status.text = @"Nenhum download em andamento";
        return;
    }
    [_downloadManager pause];
    _status.text = @"Pausando download e salvando progresso…";
    _pauseButton.enabled = NO;
    _resumeButton.enabled = NO; // Resume is enabled only after resume data is safely written.
}

- (void)resumeGameDownload
{
    if (!_downloadManager || !_downloadManager.isPaused) {
        _status.text = @"Nenhum download pausado";
        return;
    }
    [_downloadManager resume];
    if (_downloadManager.isRunning) {
        _status.text = @"Continuando download…";
        _pauseButton.enabled = YES;
        _resumeButton.enabled = NO;
    } else {
        _status.text = @"Não foi possível continuar · O link pode ter expirado ou o servidor não suporta";
    }
}

- (void)cancelGameDownload
{
    if (!_downloadManager || (!_downloadManager.isRunning && !_downloadManager.isPaused)) {
        _status.text = @"Nenhum download para cancelar";
        _cancelButton.enabled = NO;
        return;
    }
    [_downloadManager cancel];
    _downloadProgress.progress = 0;
    _status.text = @"Download cancelado";
    _downloadMainButton.enabled = YES;
    _downloadURLButton.enabled = YES;
    _downloadBackupButton.enabled = YES;
    _pauseButton.enabled = NO;
    _resumeButton.enabled = NO;
    _cancelButton.enabled = NO;
}

- (void)showGameManager
{
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* root = [NSString stringWithUTF8String:g_gameFolder.c_str()];
    NSArray<NSString*>* names = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
    unsigned long long total = 0;
    NSUInteger cpk = 0;
    BOOL hasXex = NO, hasNxeart = NO;
    NSUInteger fileCount = 0;
    // Scan the game folder for the summary only -- the per-file list is not shown.
    for (NSString* name in names) {
    NSString* full = [root stringByAppendingPathComponent:name]; BOOL directory = NO;
    if (![fm fileExistsAtPath:full isDirectory:&directory] || directory) continue;
    unsigned long long size = [[[fm attributesOfItemAtPath:full error:nil] objectForKey:NSFileSize] unsignedLongLongValue];
    total += size; fileCount++; NSString* lower = name.lowercaseString;
    if ([lower hasSuffix:@".cpk"]) cpk++; if ([lower isEqualToString:@"default.xex"]) hasXex = YES; if ([lower isEqualToString:@"nxeart"]) hasNxeart = YES;
    }
    NSString* detail = fileCount == 0 ? @"Nenhum arquivo de jogo · Instale a ISO abaixo" :
        [NSString stringWithFormat:@"Status: %@\ndefault.xex: %@ · CPK: %lu arquivos\nTotal: %lu arquivos · %.2f GB",
        (hasXex && cpk > 0 && hasNxeart) ? @"✓ Arquivos completos" : @"Arquivos incompletos", hasXex ? @"Encontrado" : @"Não encontrado", (unsigned long)cpk,
        (unsigned long)fileCount, double(total) / (1024.0 * 1024.0 * 1024.0)];
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Gerenciar Arquivos PES 2018" message:detail preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Importar / Instalar ISO" style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self chooseGameImage]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Importar MOD / PATCH" style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self chooseMods]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Gerenciar Mods (Ativar/Remover)" style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self showModManager]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Fechar" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// Mods the game reads: files straight in Mods and folders one level down.
// A mod is switched off by moving it into Mods/.disabled -- the game skips
// folders whose name starts with a dot (kernel/files.cpp ResolveForReading).
static unsigned long long PESModSize(NSString* path)
{
    NSFileManager* fm = NSFileManager.defaultManager; BOOL dir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&dir]) return 0;
    if (!dir) return [[[fm attributesOfItemAtPath:path error:nil] objectForKey:NSFileSize] unsignedLongLongValue];
    unsigned long long total = 0;
    NSDirectoryEnumerator* en = [fm enumeratorAtPath:path];
    for (NSString* sub in en) {
        NSDictionary* a = en.fileAttributes;
        if ([a[NSFileType] isEqualToString:NSFileTypeRegular]) total += [a[NSFileSize] unsignedLongLongValue];
        (void)sub;
    }
    return total;
}

static NSString* PESSizeText(unsigned long long n)
{
    if (n >= 1024ull * 1024 * 1024) return [NSString stringWithFormat:@"%.2f GB", n / (1024.0 * 1024 * 1024)];
    if (n >= 1024ull * 1024) return [NSString stringWithFormat:@"%.0f MB", n / (1024.0 * 1024)];
    return [NSString stringWithFormat:@"%.0f KB", n / 1024.0];
}

- (void)showModManager
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* mods = [NSString stringWithUTF8String:g_modsFolder.c_str()];
    NSString* off = [mods stringByAppendingPathComponent:@".disabled"];
    NSMutableArray<NSString*>* on = [NSMutableArray array], *disabled = [NSMutableArray array];
    for (NSString* n in [[fm contentsOfDirectoryAtPath:mods error:nil] ?: @[] sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        NSString* l = n.lowercaseString;
        if ([n hasPrefix:@"."] || ([l hasPrefix:@"skip"] && [l hasSuffix:@".txt"])) continue;
        [on addObject:n];
    }
    for (NSString* n in [[fm contentsOfDirectoryAtPath:off error:nil] ?: @[] sortedArrayUsingSelector:@selector(localizedStandardCompare:)])
        if (![n hasPrefix:@"."]) [disabled addObject:n];
    NSString* msg = (on.count + disabled.count) == 0 ? @"Nenhum mod · Importe em Importar MOD / PATCH" :
        [NSString stringWithFormat:@"Ativos: %lu · Inativos: %lu\nToque no mod para ativar/desativar ou excluir\nMods inativos não são carregados no jogo",
            (unsigned long)on.count, (unsigned long)disabled.count];
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Gerenciar Mods" message:msg preferredStyle:UIAlertControllerStyleAlert];
    for (NSString* n in on) {
        NSString* full = [mods stringByAppendingPathComponent:n]; BOOL dir = NO; [fm fileExistsAtPath:full isDirectory:&dir];
        NSString* title = [NSString stringWithFormat:@"✓ %@%@ · %@", dir ? @"📁 " : @"", n, PESSizeText(PESModSize(full))];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self modActions:n path:full enabled:YES]; }]];
    }
    for (NSString* n in disabled) {
        NSString* full = [off stringByAppendingPathComponent:n]; BOOL dir = NO; [fm fileExistsAtPath:full isDirectory:&dir];
        NSString* title = [NSString stringWithFormat:@"○ %@%@ · %@ (Desativado)", dir ? @"📁 " : @"", n, PESSizeText(PESModSize(full))];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction*) { [self modActions:n path:full enabled:NO]; }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Fechar" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)modActions:(NSString*)name path:(NSString*)path enabled:(BOOL)enabled
{
    NSString* mods = [NSString stringWithUTF8String:g_modsFolder.c_str()];
    NSString* off = [mods stringByAppendingPathComponent:@".disabled"];
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:name
        message:enabled ? @"Mod ativo: o jogo carregará este arquivo" : @"Mod inativo: o jogo usará o arquivo original"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:enabled ? @"Desativar Mod" : @"Ativar Mod" style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
        NSFileManager* fm = NSFileManager.defaultManager;
        NSString* destDir = enabled ? off : mods;
        [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString* dest = [destDir stringByAppendingPathComponent:name];
        NSError* err = nil;
        if ([fm fileExistsAtPath:dest]) {
            UIAlertController* a = [UIAlertController alertControllerWithTitle:@"Já existe um mod com esse nome"
                message:@"Já existe um mod com o mesmo nome na outra lista. Exclua um antes" preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:^(UIAlertAction*) { [self showModManager]; }]];
            [self presentViewController:a animated:YES completion:nil];
            return;
        }
        if (![fm moveItemAtPath:path toPath:dest error:&err]) LOGW("mods: could not move %s: %s", name.UTF8String, err.localizedDescription.UTF8String);
        else LOGI("mods: %s %s", enabled ? "disabled" : "enabled", name.UTF8String);
        [self showModManager];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Excluir Mod" style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
        UIAlertController* c = [UIAlertController alertControllerWithTitle:@"Excluir mod?"
            message:[NSString stringWithFormat:@"%@ será excluído permanentemente", name] preferredStyle:UIAlertControllerStyleAlert];
        [c addAction:[UIAlertAction actionWithTitle:@"Excluir" style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
            NSError* err = nil;
            if (![NSFileManager.defaultManager removeItemAtPath:path error:&err]) LOGW("mods: could not delete %s: %s", name.UTF8String, err.localizedDescription.UTF8String);
            else LOGI("mods: deleted %s", name.UTF8String);
            [self showModManager];
        }]];
        [c addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:^(UIAlertAction*) { [self showModManager]; }]];
        [self presentViewController:c animated:YES completion:nil];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Voltar" style:UIAlertActionStyleCancel handler:^(UIAlertAction*) { [self showModManager]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}



- (void)downloadMainGame
{
    // GoFile's contents API requires an account token. Do not call it from the
    // public iOS client or embed a secret in the IPA. Start from the public share
    // page instead; PESDownloadManager resolves supported HTTPS landing-page
    // links in-app and reports a clear error if GoFile requires browser-only JS.
    NSURL* url = nil;   // PES 2018 has no download link: the player supplies their own disc image
    if (url) [self openDownloadPopup:url];
}

- (void)downloadBackupGame
{
    // Open the Pixeldrain share page inside the in-app web popup. The page may
    // require a user gesture before it exposes the final file response; do not
    // bypass the popup with a raw API URL that can fail or lose session state.
    NSURL* url = nil;   // PES 2018 has no download link: the player supplies their own disc image
    if (url) [self openDownloadPopup:url];
}

- (void)downloadCustomURL
{
    // Open the Google Drive share page in the same in-app WKWebView flow as
    // GoFile. Drive may require a confirmation page, cookies, or an explicit
    // user gesture before it returns the actual file response; starting a
    // background URLSession request against the download endpoint directly
    // can save an HTML interstitial or fail on the confirmation redirect.
    // The popup captures only the final HTTPS file response and its scoped
    // session headers before handing it to PESDownloadManager.
    NSURL* url = nil;   // PES 2018 has no download link: the player supplies their own disc image
    if (url) [self openDownloadPopup:url];
}


- (void)openDownloadPopup:(NSURL*)url
{
    if (g_started.load() || g_installing.load() || _downloadManager.isRunning) {
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Não é possível iniciar o download agora"
            message:@"Aguarde o download ou instalação atual terminar, ou cancele antes" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    PESDownloadWebViewController* popup = [PESDownloadWebViewController new];
    popup.modalPresentationStyle = UIModalPresentationFormSheet;
    popup.preferredContentSize = CGSizeMake(900, 620);
    __weak typeof(self) weakSelf = self;
    popup.onDirectURL = ^(NSURL* directURL, NSDictionary<NSString *, NSString *> *headers) {
        __strong typeof(weakSelf) self = weakSelf;
        if (self) [self streamOrDownloadGame:directURL headers:headers];
    };
    [self presentViewController:popup animated:YES completion:^{
        [popup loadShareURL:url];
    }];
}

// Install as it downloads when the server can send parts of the file: the
// image is read in ranges and only the game's files are written, so the
// phone needs room for the installed game (about 7 GB) rather than the image
// and the game together (about 16 GB). The app has to stay open for it. A
// server that cannot send ranges gets the ordinary background download.
- (void)streamOrDownloadGame:(NSURL*)url headers:(NSDictionary<NSString *, NSString *> *)headers
{
    if (g_started.load() || g_installing.load()) return;
    _launcher.hidden = NO;
    _status.text = @"Verificando se o servidor suporta instalação durante o download...";
    _downloadMainButton.enabled = NO;
    _downloadURLButton.enabled = NO;
    _downloadBackupButton.enabled = NO;
    NSDictionary<NSString *, NSString *> *sent = headers ?: @{};
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint64_t size = 0;
        std::string why;
        const bool ranges = ios::remote::Probe(url, sent, size, why);
        if (ranges)
            LOGI("ios: %s sends ranges (%.2f GB): installing while downloading", url.host.UTF8String ?: "?", size / 1e9);
        else
            LOGI("ios: %s cannot send ranges (%s): downloading the image first", url.host.UTF8String ?: "?", why.c_str());
        const std::string name = ranges ? ios::remote::Register(url, sent, size) : std::string();
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (ranges) [self installStreaming:name];
            else [self startGameDownload:url headers:sent];
        });
    });
}

- (void)installStreaming:(const std::string&)name
{
    if (g_started.load() || g_installing.load()) return;
    g_installFailed.store(false);
    g_installing.store(true);
    {
        std::lock_guard lock(g_installLock);
        g_installText = "Baixando e instalando · Mantenha o app aberto até concluir";
    }
    _status.text = @"Baixando e instalando · Mantenha o app aberto até concluir";
    _downloadProgress.progress = 0.0f;
    _downloadStatus.hidden = NO;
    _downloadStatus.text = @"Iniciando…";
    [_downloadPanel bringSubviewToFront:_downloadStatus];
    [UIApplication.sharedApplication setIdleTimerDisabled:YES];
    // A few seconds more if the player switches away: enough to finish the
    // piece being written. The rest carries on from there next time.
    __block UIBackgroundTaskIdentifier backgroundTask = UIBackgroundTaskInvalid;
    backgroundTask = [UIApplication.sharedApplication
        beginBackgroundTaskWithName:@"PES2018 install" expirationHandler:^{
            install::CancelInstall();
            [UIApplication.sharedApplication endBackgroundTask:backgroundTask];
            backgroundTask = UIBackgroundTaskInvalid;
        }];
    void (^endBackground)(void) = ^{
        if (backgroundTask == UIBackgroundTaskInvalid) return;
        [UIApplication.sharedApplication endBackgroundTask:backgroundTask];
        backgroundTask = UIBackgroundTaskInvalid;
    };
    __strong typeof(self) strongSelf = self;
    std::thread([name, strongSelf, endBackground] {
        std::string errorText;
        const bool ok = install::InstallFrom(name, errorText, &InstallReport, nullptr);
        if (!ok)
        {
            std::lock_guard lock(g_installLock);
            g_installText = errorText == "cancelled"
                ? std::string("Instalação pausada ao sair do app · Baixe o mesmo link novamente para continuar")
                : std::string("Falha no download e instalação: ") + errorText +
                  " · Toque em baixar novamente para continuar de onde parou";
        }
        g_installing.store(false);
        if (!ok) g_installFailed.store(true);
        dispatch_async(dispatch_get_main_queue(), ^{
            [UIApplication.sharedApplication setIdleTimerDisabled:NO];
            endBackground();
            strongSelf->_status.text = ok ? @"Download e instalação concluídos · Pressione JOGAR"
                                          : [NSString stringWithUTF8String:g_installText.c_str()];
            strongSelf->_downloadMainButton.enabled = YES;
            strongSelf->_downloadURLButton.enabled = YES;
            strongSelf->_downloadBackupButton.enabled = YES;
            [strongSelf startWhenFilesAreThere];
        });
    }).detach();
}

- (void)startGameDownload:(NSURL*)url
{
    [self startGameDownload:url headers:@{}];
}

- (void)startGameDownload:(NSURL*)url headers:(NSDictionary<NSString *, NSString *> *)headers
{
    if (g_started.load() || g_installing.load()) return;
    if (!_downloadManager) _downloadManager = [PESDownloadManager sharedManager];
    _launcher.hidden = NO;
    _status.text = @"Falha ao instalar arquivo baixado: ";
    _downloadProgress.progress = 0;
    _downloadMainButton.enabled = NO;
    _downloadURLButton.enabled = NO;
    _downloadBackupButton.enabled = NO;
    [_downloadManager startURL:url headers:headers ?: @{} progress:^(int64_t received, int64_t expected, double speed) {
        double mb = double(received) / (1024.0 * 1024.0);
        double mbps = speed / (1024.0 * 1024.0);
        self->_pauseButton.enabled = self->_downloadManager.isRunning && !self->_downloadManager.isPaused;
        self->_resumeButton.enabled = self->_downloadManager.isPaused && !self->_downloadManager.isRunning;
        self->_cancelButton.enabled = YES;
        if (expected > 0) {
            double percent = 100.0 * double(received) / double(expected);
            self->_downloadProgress.progress = (float)std::max(0.0, std::min(1.0, double(received) / double(expected)));
            const double remaining = speed > 0 ? double(expected - received) / speed : 0;
            self->_downloadStatus.text = [NSString stringWithFormat:@"%.1f%%  ·  %.2f / %.2f GB  ·  %.2f MB/s  ·  restam %.0f seg",
                percent, double(received) / 1e9, double(expected) / 1e9, mbps, remaining];
        } else {
            self->_downloadStatus.text = [NSString stringWithFormat:@"Baixando %.1f MB  ·  %.2f MB/s", mb, mbps];
        }
    } completion:^(NSURL* fileURL, NSString* sha256, NSError* error) {
        if (error || !fileURL) {
            self->_status.text = [NSString stringWithFormat:@"Falha no download\n%@", error.localizedDescription ?: @"Arquivo baixado não encontrado"];
            self->_downloadMainButton.enabled = YES;
            self->_downloadURLButton.enabled = YES;
            self->_downloadBackupButton.enabled = YES;
            self->_pauseButton.enabled = NO;
            self->_resumeButton.enabled = NO;
            self->_cancelButton.enabled = NO;
            return;
        }
        self->_downloadMainButton.enabled = YES;
        self->_downloadURLButton.enabled = YES;
        self->_downloadBackupButton.enabled = YES;
        self->_pauseButton.enabled = NO;
        self->_resumeButton.enabled = NO;
        self->_cancelButton.enabled = NO;
        self->_downloadProgress.progress = 0.0f;
        self->_downloadStatus.hidden = NO;
        self->_downloadStatus.text = @"Download concluído · Preparando instalação da ISO…";
        [self->_downloadPanel bringSubviewToFront:self->_downloadStatus];
        g_installFailed.store(false);
        g_installing.store(true);
        const std::string image = fileURL.path.UTF8String ?: "";
        __strong typeof(self) strongSelf = self;
        std::thread([image, strongSelf] {
            std::string errorText;
            LOGI("ios: installing downloaded ISO %s", image.c_str());
            const bool ok = install::InstallFrom(image, errorText, &InstallReport, nullptr);
            if (ok) {
                LOGI("ios: downloaded ISO passed installer validation");
                RemoveInstalledDiscImage(image);
            } else {
                std::lock_guard lock(g_installLock);
                g_installText = std::string("Falha ao instalar arquivo baixado: ") + errorText;
            }
            g_installing.store(false);
            if (!ok) g_installFailed.store(true);
            dispatch_async(dispatch_get_main_queue(), ^{
                strongSelf->_status.text = ok ? @"Jogo verificado e instalado · Pressione JOGAR"
                                        : [NSString stringWithUTF8String:g_installText.c_str()];
                strongSelf->_downloadMainButton.enabled = YES;
                strongSelf->_downloadURLButton.enabled = YES;
                strongSelf->_downloadBackupButton.enabled = YES;
                [strongSelf startWhenFilesAreThere];
            });
        }).detach();
    }];
}

- (void)showDownloadControls
{
    if (!_downloadManager) return;
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Controles de Download"
        message:(_downloadManager.isPaused ? @"Download pausado" : @"Baixando PES 2018")
        preferredStyle:UIAlertControllerStyleActionSheet];
    if (_downloadManager.isPaused && _downloadManager.isRunning) {
        // Resume data is still being produced; do not offer Resume until pause completes.
        alert.message = @"Pausando download e salvando progresso…";
    } else if (_downloadManager.isPaused) {
        [alert addAction:[UIAlertAction actionWithTitle:@"Continuar download" style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
            [self->_downloadManager resume];
            if (self->_downloadManager.isRunning) {
                self->_status.text = @"Continuando download…";
                [self->_downloadControlsButton setTitle:@"Pausar / Cancelar download" forState:UIControlStateNormal];
            } else {
                self->_status.text = @"Não foi possível continuar. O link pode ter expirado ou o servidor não suporta";
            }
        }]];
    } else if (_downloadManager.isRunning) {
        [alert addAction:[UIAlertAction actionWithTitle:@"Pausar download" style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
            [self->_downloadManager pause];
            self->_status.text = @"Pausando download…";
            [self->_downloadControlsButton setTitle:@"Continuar / Cancelar" forState:UIControlStateNormal];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancelar download" style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
        [self->_downloadManager cancel];
        self->_downloadControlsButton.hidden = YES;
        self->_status.text = @"Download cancelado";
        self->_status.hidden = NO;
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Fechar" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSArray<NSDictionary*>*)launcherSettingItemsForCategory:(NSString*)category
{
    NSArray<NSDictionary*>* items = @[];
    NSString* heading = @"Configurações";
    if ([category isEqualToString:@"display"]) {
        heading = @"Tela / Vídeo";
        items = @[
            @{@"key":@"resolution", @"title":@"Resolução", @"options":@[
                @{@"title":@"Economia · 960 × 540", @"value":@"performance"},
                @{@"title":@"Native · 1280 × 720", @"value":@"native"},
                @{@"title":@"Sharp · 720p + FSR", @"value":@"sharp"},
                @{@"title":@"Sharp · 1080p + FSR", @"value":@"fsr1080"}]},
            @{@"key":@"widescreen", @"title":@"Tela Cheia (Widescreen)", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]}
        ];
    } else if ([category isEqualToString:@"graphics"]) {
        heading = @"Gráficos";
        items = @[
            @{@"key":@"aa_level", @"title":@"Anti-aliasing", @"options":@[
                @{@"title":@"Fechar", @"value":@"off"}, @{@"title":@"2×", @"value":@"on"},
                @{@"title":@"4×", @"value":@"4"}]},
            @{@"key":@"dynamic_res", @"title":@"Resolução Dinâmica", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"crowd", @"title":@"Torcida no Estádio", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Desativado · Mais FPS", @"value":@NO}]},
            @{@"key":@"launcher_music", @"title":@"Música no Menu (pasta Music)", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"aniso", @"title":@"Texture filtering", @"options":@[
                @{@"title":@"4×", @"value":@"4"}, @{@"title":@"8×", @"value":@"8"},
                @{@"title":@"16×", @"value":@"16"}]},
            @{@"key":@"fsr_sharpness", @"title":@"Nitidez FSR", @"options":@[
                @{@"title":@"Suave", @"value":@"0.8"}, @{@"title":@"Médio", @"value":@"0.4"},
                @{@"title":@"Nítido", @"value":@"0.2"}, @{@"title":@"Máxima", @"value":@"0"}]},
            @{@"key":@"colour", @"title":@"Cor", @"options":@[
                @{@"title":@"Natural", @"value":@"natural"}, @{@"title":@"Vívido", @"value":@"vivid"},
                @{@"title":@"Extra Vívido", @"value":@"extra"}]},
            @{@"key":@"brightness", @"title":@"Brilho", @"options":@[
                @{@"title":@"Mais Escuro", @"value":@"darker"}, @{@"title":@"Normal", @"value":@"normal"},
                @{@"title":@"Mais Claro", @"value":@"brighter"}]},
            @{@"key":@"ball_size", @"title":@"Tamanho da Bola", @"options":@[
                @{@"title":@"Normal", @"value":@"1"}, @{@"title":@"Grande", @"value":@"1.25"},
                @{@"title":@"Maior", @"value":@"1.5"}, @{@"title":@"Muito Grande", @"value":@"2"}]},
            @{@"key":@"astc", @"title":@"Compressão de Textura (ASTC)", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]}
        ];
    } else if ([category isEqualToString:@"performance"]) {
        heading = @"Desempenho";
        items = @[
            @{@"key":@"quality_preset", @"title":@"Predefinição Gráfica", @"options":@[
                @{@"title":@"Baixo · Aparelho básico", @"value":@"low"},
                @{@"title":@"Médio · Equilibrado", @"value":@"medium"},
                @{@"title":@"Alto · Foco em gráficos", @"value":@"high"},
                @{@"title":@"Personalizado", @"value":@"custom"}]},
            @{@"key":@"framerate", @"title":@"Taxa de Quadros (FPS)", @"options":@[
                @{@"title":@"60 FPS · Fluido", @"value":@"60"},
                @{@"title":@"30 FPS · Economia de bateria", @"value":@"30"},
                @{@"title":@"30 FPS + Frame Gen · Fluidez de 60", @"value":@"30fg"}]},
            @{@"key":@"thermal_protection", @"title":@"Proteção Térmica Automática", @"options":@[
                @{@"title":@"Ativado · Reduz carga ao esquentar", @"value":@YES},
                @{@"title":@"Desativado · Gráficos normais", @"value":@NO}]},
            @{@"key":@"show_fps", @"title":@"Mostrar FPS", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"show_ball", @"title":@"Bola Flutuante ⚽", @"options":@[
                @{@"title":@"Ativado · Mostrar na partida", @"value":@YES}, @{@"title":@"Tamanho da Fonte do FPS", @"value":@NO}]},
            @{@"key":@"fps_top_right", @"title":@"Posição do FPS", @"options":@[
                @{@"title":@"Canto Superior Esquerdo", @"value":@NO}, @{@"title":@"Canto Superior Direito", @"value":@YES}]},
            @{@"key":@"hud_fps_size", @"title":@"Tamanho da Fonte do FPS", @"options":@[
                @{@"title":@"Pequeno 10", @"value":@10}, @{@"title":@"Normal 11", @"value":@11},
                @{@"title":@"Grande 12", @"value":@12}, @{@"title":@"Máximo 13", @"value":@13}]},
            @{@"key":@"hud_thermal_thickness", @"title":@"Espessura da Barra Térmica", @"options":@[
                @{@"title":@"Fina 2", @"value":@2}, @{@"title":@"Normal 5", @"value":@5},
                @{@"title":@"Grossa 8", @"value":@8}, @{@"title":@"Muito Grossa 11", @"value":@11}]},
            @{@"key":@"hud_scale", @"title":@"Tamanho do HUD", @"options":@[
                @{@"title":@"Muito Pequeno 50%", @"value":@"0.5"}, @{@"title":@"Pequeno 65%", @"value":@"0.65"},
                @{@"title":@"Médio 75%", @"value":@"0.75"}, @{@"title":@"Grande 100%", @"value":@"1.0"}]},
            @{@"key":@"hud_alpha", @"title":@"Opacidade do HUD", @"options":@[
                @{@"title":@"Muito Transparente 30%", @"value":@"0.3"}, @{@"title":@"Transparente 50%", @"value":@"0.5"},
                @{@"title":@"Normal 70%", @"value":@"0.7"}, @{@"title":@"Opaco 100%", @"value":@"1.0"}]}
        ];
    } else {
        heading = @"Controles";
        items = @[
            @{@"key":@"haptics", @"title":@"Vibração", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"manual_pass", @"title":@"Passe Manual", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"full_pad", @"title":@"Controle Completo na Tela", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"pad_player2", @"title":@"2 Jogadores (Tela + Controle)", @"options":@[
                @{@"title":@"Desativado · Controle substitui tela", @"value":@NO},
                @{@"title":@"Ativado · Controle é Jogador 2", @"value":@YES}]},
            @{@"key":@"pause_on_leave", @"title":@"Pausar ao Sair do App", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]}
        ];
    }

    return items;
}

// Moving between two settings pages: closing one and opening the next slid
// the launcher into view between them. Cover the screen with a picture of the
// old page, swap the pages underneath without animation, then fade it out.
// The launcher changes shape when the game is installed, a key is added and
// so on. Cross-fade into the new layout instead of jumping to it.
- (void)relayoutSmoothly
{
    [self.view setNeedsLayout];
    if (!_launcher || _launcher.hidden || !self.view.window) return;
    [UIView transitionWithView:_launcher duration:0.28
        options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionAllowAnimatedContent
        animations:^{ [self.view layoutIfNeeded]; } completion:nil];
}

- (void)swapPage:(UIViewController*)page to:(void (^)(void))next
{
    UIWindow* window = self.view.window;
    UIView* cover = [page.view snapshotViewAfterScreenUpdates:NO];
    if (cover && window) { cover.frame = window.bounds; [window addSubview:cover]; }
    [page dismissViewControllerAnimated:NO completion:^{
        self->_swappingPage = true;
        next();
        self->_swappingPage = false;
        [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseOut
            animations:^{ cover.alpha = 0; } completion:^(BOOL) { [cover removeFromSuperview]; }];
    }];
}

- (void)showLauncherSettings
{
    UIViewController* page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    page.view.backgroundColor = PESThemeBG(); page.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    const CGFloat scale = MIN(1.12, MAX(0.86, MIN(self.view.bounds.size.width, self.view.bounds.size.height) / 390.0));
    _settingsController = page;
    UIStackView* root = [UIStackView new];
    root.axis = UILayoutConstraintAxisVertical; root.spacing = 8 * scale; root.translatesAutoresizingMaskIntoConstraints = NO;
    [page.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [root.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [root.topAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.topAnchor constant:10],
        [root.bottomAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.bottomAnchor constant:-10]
    ]];
    UILabel* title = [UILabel new]; title.text = @"Configurações PES 2018";
    title.font = [UIFont systemFontOfSize:23 * scale weight:UIFontWeightBold]; title.textColor = UIColor.labelColor;
    [root addArrangedSubview:title];
    UILabel* hint = [UILabel new]; hint.text = @"Ajuste tudo em uma tela · Toque em um item para escolher";
    hint.font = [UIFont systemFontOfSize:13 * scale]; hint.textColor = UIColor.secondaryLabelColor;
    [root addArrangedSubview:hint];
    UIScrollView* scroll = [UIScrollView new]; scroll.translatesAutoresizingMaskIntoConstraints = NO; scroll.alwaysBounceVertical = YES;
    [root addArrangedSubview:scroll];
    UIStackView* rows = [UIStackView new]; rows.axis = UILayoutConstraintAxisVertical; rows.spacing = 7;
    rows.translatesAutoresizingMaskIntoConstraints = NO; [scroll addSubview:rows];
    [NSLayoutConstraint activateConstraints:@[
        [rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [rows.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];
    NSArray* categories = @[
        @{@"title":@"Tela / Vídeo", @"key":@"display"},
        @{@"title":@"Gráficos", @"key":@"graphics"},
        @{@"title":@"Desempenho", @"key":@"performance"},
        @{@"title":@"Controles", @"key":@"controls"}
    ];
    for (NSDictionary* category in categories) {
        UILabel* section = [UILabel new]; section.text = category[@"title"];
        section.font = [UIFont systemFontOfSize:17 * scale weight:UIFontWeightBold];
        section.textColor = [UIColor colorWithRed:0.12 green:0.42 blue:0.78 alpha:1];
        [rows addArrangedSubview:section];
        for (NSDictionary* item in [self launcherSettingItemsForCategory:category[@"key"]]) {
            id current = [NSUserDefaults.standardUserDefaults objectForKey:item[@"key"]];
            NSString* selectedTitle = @"Não definido";
            for (NSDictionary* option in item[@"options"])
                if (current && [current isEqual:option[@"value"]]) { selectedTitle = option[@"title"]; break; }
            UIButton* button = [UIButton buttonWithType:UIButtonTypeSystem];
            button.accessibilityIdentifier = item[@"key"];
            button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
            button.backgroundColor = PESCardBG();
            button.layer.cornerRadius = 9;
            button.contentEdgeInsets = UIEdgeInsetsMake(8 * scale, 12, 8 * scale, 12);
            button.titleLabel.numberOfLines = 2;
            button.titleLabel.font = [UIFont systemFontOfSize:14 * scale weight:UIFontWeightMedium];
            [button setTitle:[NSString stringWithFormat:@"%@\nAtual: %@   ›", item[@"title"], selectedTitle] forState:UIControlStateNormal];
            [button setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
            [button addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
                UIAlertController* picker = [UIAlertController alertControllerWithTitle:item[@"title"]
                    message:@"Selecione a opção desejada" preferredStyle:UIAlertControllerStyleActionSheet];
                for (NSDictionary* option in item[@"options"]) {
                    NSString* optionTitle = option[@"title"];
                    id optionValue = option[@"value"];
                    [picker addAction:[UIAlertAction actionWithTitle:optionTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction* choice) {
                        [self applyLauncherSettingValue:optionValue item:item category:category[@"key"]];
                        // A preset can change several settings at once. Refresh every
                        // visible row from defaults without dismissing or rebuilding the page.
                        NSUserDefaults* updatedDefaults = NSUserDefaults.standardUserDefaults;
                        for (NSDictionary* refreshCategory in categories) {
                            for (NSDictionary* refreshItem in [self launcherSettingItemsForCategory:refreshCategory[@"key"]]) {
                                id refreshedValue = [updatedDefaults objectForKey:refreshItem[@"key"]];
                                NSString* refreshedTitle = @"Não definido";
                                for (NSDictionary* refreshedOption in refreshItem[@"options"]) {
                                    if (refreshedValue && [refreshedValue isEqual:refreshedOption[@"value"]]) {
                                        refreshedTitle = refreshedOption[@"title"];
                                        break;
                                    }
                                }
                                for (UIView* candidate in rows.arrangedSubviews) {
                                    if (![candidate isKindOfClass:UIButton.class]) continue;
                                    UIButton* visibleRow = (UIButton*)candidate;
                                    if ([visibleRow.accessibilityIdentifier isEqualToString:refreshItem[@"key"]]) {
                                        [visibleRow setTitle:[NSString stringWithFormat:@"%@\nAtual: %@   ›",
                                            refreshItem[@"title"], refreshedTitle] forState:UIControlStateNormal];
                                        break;
                                    }
                                }
                            }
                        }
                    }]];
                }
                [picker addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
                if (picker.popoverPresentationController) {
                    picker.popoverPresentationController.sourceView = button;
                    picker.popoverPresentationController.sourceRect = button.bounds;
                }
                [page presentViewController:picker animated:YES completion:nil];
            }] forControlEvents:UIControlEventTouchUpInside];
            [rows addArrangedSubview:button];
            [button.heightAnchor constraintGreaterThanOrEqualToConstant:48 * scale].active = YES;
        }
    }
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"Fechar" forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    PESStyleClose(close);
    close.layer.cornerRadius = 10;
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:close];
    [self presentViewController:page animated:!_swappingPage completion:nil];
}

- (void)showLauncherSettingsCategory:(NSString*)category
{
    NSArray<NSDictionary*>* items = @[];
    NSString* heading = @"Configurações";
    if ([category isEqualToString:@"display"]) {
        heading = @"Tela / Vídeo";
        items = @[
            @{@"key":@"resolution", @"title":@"Resolução", @"options":@[
                @{@"title":@"Economia · 960 × 540", @"value":@"performance"},
                @{@"title":@"Native · 1280 × 720", @"value":@"native"},
                @{@"title":@"Sharp · 720p + FSR", @"value":@"sharp"},
                @{@"title":@"Sharp · 1080p + FSR", @"value":@"fsr1080"}]},
            @{@"key":@"widescreen", @"title":@"Tela Cheia (Widescreen)", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]}
        ];
    } else if ([category isEqualToString:@"graphics"]) {
        heading = @"Gráficos";
        items = @[
            @{@"key":@"aa_level", @"title":@"Anti-aliasing", @"options":@[
                @{@"title":@"Fechar", @"value":@"off"}, @{@"title":@"2×", @"value":@"on"},
                @{@"title":@"4×", @"value":@"4"}]},
            @{@"key":@"dynamic_res", @"title":@"Resolução Dinâmica", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"crowd", @"title":@"Torcida no Estádio", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Desativado · Mais FPS", @"value":@NO}]},
            @{@"key":@"launcher_music", @"title":@"Música no Menu (pasta Music)", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"aniso", @"title":@"Texture filtering", @"options":@[
                @{@"title":@"4×", @"value":@"4"}, @{@"title":@"8×", @"value":@"8"},
                @{@"title":@"16×", @"value":@"16"}]},
            @{@"key":@"fsr_sharpness", @"title":@"Nitidez FSR", @"options":@[
                @{@"title":@"Suave", @"value":@"0.8"}, @{@"title":@"Médio", @"value":@"0.4"},
                @{@"title":@"Nítido", @"value":@"0.2"}, @{@"title":@"Máxima", @"value":@"0"}]},
            @{@"key":@"colour", @"title":@"Cor", @"options":@[
                @{@"title":@"Natural", @"value":@"natural"}, @{@"title":@"Vívido", @"value":@"vivid"},
                @{@"title":@"Extra Vívido", @"value":@"extra"}]},
            @{@"key":@"brightness", @"title":@"Brilho", @"options":@[
                @{@"title":@"Mais Escuro", @"value":@"darker"}, @{@"title":@"Normal", @"value":@"normal"},
                @{@"title":@"Mais Claro", @"value":@"brighter"}]},
            @{@"key":@"ball_size", @"title":@"Tamanho da Bola", @"options":@[
                @{@"title":@"Normal", @"value":@"1"}, @{@"title":@"Grande", @"value":@"1.25"},
                @{@"title":@"Maior", @"value":@"1.5"}, @{@"title":@"Muito Grande", @"value":@"2"}]},
            @{@"key":@"astc", @"title":@"Compressão de Textura (ASTC)", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]}
        ];
    } else if ([category isEqualToString:@"performance"]) {
        heading = @"Desempenho";
        items = @[
            @{@"key":@"quality_preset", @"title":@"Predefinição Gráfica", @"options":@[
                @{@"title":@"Baixo · Aparelho da Xuxa", @"value":@"low"},
                @{@"title":@"Médio · Equilibrado", @"value":@"medium"},
                @{@"title":@"Alto · Foco em gráficos", @"value":@"high"},
                @{@"title":@"Personalizado", @"value":@"custom"}]},
            @{@"key":@"framerate", @"title":@"Taxa de Quadros (FPS)", @"options":@[
                @{@"title":@"60 FPS · Fluido", @"value":@"60"},
                @{@"title":@"30 FPS · Economia de bateria", @"value":@"30"},
                @{@"title":@"30 FPS + Frame Gen · Fluidez de 60", @"value":@"30fg"}]},
            @{@"key":@"thermal_protection", @"title":@"Proteção Térmica Automática", @"options":@[
                @{@"title":@"Ativado · Reduz carga ao esquentar", @"value":@YES},
                @{@"title":@"Desativado · Gráficos normais", @"value":@NO}]},
            @{@"key":@"show_fps", @"title":@"Mostrar FPS", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"show_ball", @"title":@"Bola Flutuante ⚽", @"options":@[
                @{@"title":@"Ativado · Mostrar na partida", @"value":@YES}, @{@"title":@"Tamanho da Fonte do FPS", @"value":@NO}]},
            @{@"key":@"fps_top_right", @"title":@"Posição do FPS", @"options":@[
                @{@"title":@"Canto Superior Esquerdo", @"value":@NO}, @{@"title":@"Canto Superior Direito", @"value":@YES}]},
            @{@"key":@"hud_fps_size", @"title":@"Tamanho da Fonte do FPS", @"options":@[
                @{@"title":@"Pequeno 10", @"value":@10}, @{@"title":@"Normal 11", @"value":@11},
                @{@"title":@"Grande 12", @"value":@12}, @{@"title":@"Máximo 13", @"value":@13}]},
            @{@"key":@"hud_thermal_thickness", @"title":@"Espessura da Barra Térmica", @"options":@[
                @{@"title":@"Fina 2", @"value":@2}, @{@"title":@"Normal 5", @"value":@5},
                @{@"title":@"Grossa 8", @"value":@8}, @{@"title":@"Muito Grossa 11", @"value":@11}]},
            @{@"key":@"hud_scale", @"title":@"Tamanho do HUD", @"options":@[
                @{@"title":@"Muito Pequeno 50%", @"value":@"0.5"}, @{@"title":@"Pequeno 65%", @"value":@"0.65"},
                @{@"title":@"Médio 75%", @"value":@"0.75"}, @{@"title":@"Grande 100%", @"value":@"1.0"}]},
            @{@"key":@"hud_alpha", @"title":@"Opacidade do HUD", @"options":@[
                @{@"title":@"Muito Transparente 30%", @"value":@"0.3"}, @{@"title":@"Transparente 50%", @"value":@"0.5"},
                @{@"title":@"Normal 70%", @"value":@"0.7"}, @{@"title":@"Opaco 100%", @"value":@"1.0"}]}
        ];
    } else {
        heading = @"Controles";
        items = @[
            @{@"key":@"haptics", @"title":@"Vibração", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"manual_pass", @"title":@"Passe Manual", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"full_pad", @"title":@"Controle Completo na Tela", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]},
            @{@"key":@"pad_player2", @"title":@"2 Jogadores (Tela + Controle)", @"options":@[
                @{@"title":@"Desativado · Controle substitui tela", @"value":@NO},
                @{@"title":@"Ativado · Controle é Jogador 2", @"value":@YES}]},
            @{@"key":@"pause_on_leave", @"title":@"Pausar ao Sair do App", @"options":@[
                @{@"title":@"Ativado", @"value":@YES}, @{@"title":@"Fechar", @"value":@NO}]}
        ];
    }

    UIViewController* page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    page.view.backgroundColor = PESThemeBG(); page.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    const CGFloat shortSide = MIN(self.view.bounds.size.width, self.view.bounds.size.height);
    const CGFloat uiScale = MIN(1.12, MAX(0.86, shortSide / 390.0)); _settingsController = page;
    UIStackView* root = [[UIStackView alloc] initWithFrame:CGRectZero];
    root.axis = UILayoutConstraintAxisVertical; root.spacing = 9 * uiScale; root.translatesAutoresizingMaskIntoConstraints = NO;
    [page.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.leadingAnchor constant:18 * uiScale],
        [root.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-18 * uiScale],
        [root.topAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.topAnchor constant:12 * uiScale],
        [root.bottomAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.bottomAnchor constant:-12 * uiScale]
    ]];
    UIButton* back = [UIButton buttonWithType:UIButtonTypeSystem];
    [back setTitle:@"‹  Configurações" forState:UIControlStateNormal]; back.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [back setTitleColor:PESLime() forState:UIControlStateNormal];
    [back addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [self swapPage:page to:^{ [self showLauncherSettings]; }];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:back];
    UILabel* title = [UILabel new]; title.text = heading; title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    title.textColor = UIColor.labelColor; title.font = [UIFont systemFontOfSize:22 * uiScale weight:UIFontWeightBold]; [root addArrangedSubview:title];
    UIScrollView* scroll = [UIScrollView new]; scroll.translatesAutoresizingMaskIntoConstraints = NO; [root addArrangedSubview:scroll];
    UIStackView* rows = [[UIStackView alloc] initWithFrame:CGRectZero];
    rows.axis = UILayoutConstraintAxisVertical; rows.spacing = 7; rows.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:rows];
    [NSLayoutConstraint activateConstraints:@[
        [rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [rows.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    for (NSDictionary* item in items) {
        id current = [defaults objectForKey:item[@"key"]]; NSString* valueTitle = @"Não definido";
        for (NSDictionary* option in item[@"options"]) if (current && [current isEqual:option[@"value"]]) { valueTitle = option[@"title"]; break; }
        UIButton* row = [UIButton buttonWithType:UIButtonTypeSystem];
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        row.backgroundColor = PESCardBG(); row.layer.cornerRadius = 10;
        row.contentEdgeInsets = UIEdgeInsetsMake(10 * uiScale, 12 * uiScale, 10 * uiScale, 12 * uiScale);
        [row setTitle:[NSString stringWithFormat:@"%@\n%@", item[@"title"], valueTitle] forState:UIControlStateNormal];
        [row setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
        row.titleLabel.numberOfLines = 2; row.titleLabel.font = [UIFont systemFontOfSize:16 * uiScale weight:UIFontWeightMedium];
        [row addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
            UIAlertController* picker = [UIAlertController alertControllerWithTitle:item[@"title"]
                message:@"Selecione a opção desejada · Salvo automaticamente"
                preferredStyle:UIAlertControllerStyleActionSheet];
            for (NSDictionary* option in item[@"options"]) {
                id optionValue = option[@"value"];
                NSString* optionTitle = option[@"title"];
                NSString* displayTitle = (current && [current isEqual:optionValue])
                    ? [NSString stringWithFormat:@"✓ %@", optionTitle] : optionTitle;
                [picker addAction:[UIAlertAction actionWithTitle:displayTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction* choice) {
                    [self applyLauncherSettingValue:optionValue item:item category:category];
                    [row setTitle:[NSString stringWithFormat:@"%@\n%@", item[@"title"], optionTitle]
                         forState:UIControlStateNormal];
                }]];
            }
            [picker addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
            picker.popoverPresentationController.sourceView = row;
            picker.popoverPresentationController.sourceRect = row.bounds;
            [page presentViewController:picker animated:YES completion:nil];
        }] forControlEvents:UIControlEventTouchUpInside];
        [rows addArrangedSubview:row]; [row.heightAnchor constraintGreaterThanOrEqualToConstant:54 * uiScale].active = YES;
    }
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"Fechar" forState:UIControlStateNormal]; [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) { [page dismissViewControllerAnimated:YES completion:nil]; }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:close];
    [self presentViewController:page animated:!_swappingPage completion:nil];
}

- (void)applyLauncherSettingValue:(id)value item:(NSDictionary*)item category:(NSString*)category
{
    NSString* key = item[@"key"];
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:value forKey:key];
    NSSet<NSString*>* profileKeys = [NSSet setWithArray:@[
        @"resolution", @"aa_level", @"dynamic_res", @"crowd", @"aniso", @"astc", @"framerate"
    ]];
    if ([profileKeys containsObject:key]) [defaults setObject:@"custom" forKey:@"quality_preset"];
    ApplyUserSettings();
    if ([key isEqualToString:@"thermal_protection"])
        UpdateThermalStatus(); // apply the current iOS thermal state immediately, without waiting for another notification
    if ([key isEqualToString:@"haptics"] || [key isEqualToString:@"manual_pass"] ||
        [key isEqualToString:@"full_pad"] || [key isEqualToString:@"button_type"])
        [_touch reloadSettings];
    if ([key isEqualToString:@"hud_fps_size"] || [key isEqualToString:@"hud_thermal_thickness"] ||
        [key isEqualToString:@"hud_alpha"])
        [_thermalHUD applySettings];
    if ([key isEqualToString:@"fps_top_right"] || [key isEqualToString:@"show_fps"] ||
        [key isEqualToString:@"hud_fps_size"] || [key isEqualToString:@"hud_thermal_thickness"] ||
        [key isEqualToString:@"hud_scale"] || [key isEqualToString:@"hud_alpha"])
        [self viewDidLayoutSubviews];
    // The unified settings page refreshes itself after the selection; do not open a second screen here.
}

- (void)showLauncherSettingChoice:(NSDictionary*)item category:(NSString*)category
{
    UIViewController* page = [UIViewController new];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    page.view.backgroundColor = PESThemeBG(); page.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    const CGFloat shortSide = MIN(self.view.bounds.size.width, self.view.bounds.size.height);
    const CGFloat uiScale = MIN(1.12, MAX(0.86, shortSide / 390.0));
    _settingsController = page;
    UIStackView* root = [[UIStackView alloc] initWithFrame:CGRectZero];
    root.axis = UILayoutConstraintAxisVertical; root.spacing = 9 * uiScale; root.translatesAutoresizingMaskIntoConstraints = NO;
    [page.view addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.leadingAnchor constant:18 * uiScale],
        [root.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-18 * uiScale],
        [root.topAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.topAnchor constant:12 * uiScale],
        [root.bottomAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.bottomAnchor constant:-12 * uiScale]
    ]];
    UIButton* back = [UIButton buttonWithType:UIButtonTypeSystem];
    [back setTitle:@"‹  Voltar à categoria" forState:UIControlStateNormal];
    back.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [back setTitleColor:PESLime() forState:UIControlStateNormal];
    [back addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [self swapPage:page to:^{ [self showLauncherSettingsCategory:category]; }];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:back];
    UILabel* title = [UILabel new]; title.text = item[@"title"];
    title.font = [UIFont systemFontOfSize:23 * uiScale weight:UIFontWeightBold]; title.textColor = UIColor.labelColor;
    [root addArrangedSubview:title];
    UILabel* hint = [UILabel new]; hint.text = @"Selecione a opção desejada · Salvo automaticamente";
    hint.font = [UIFont systemFontOfSize:14 * uiScale]; hint.textColor = UIColor.secondaryLabelColor;
    [root addArrangedSubview:hint];
    UIScrollView* scroll = [UIScrollView new]; scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [root addArrangedSubview:scroll];
    UIStackView* rows = [[UIStackView alloc] initWithFrame:CGRectZero];
    rows.axis = UILayoutConstraintAxisVertical; rows.spacing = 8; rows.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:rows];
    [NSLayoutConstraint activateConstraints:@[
        [rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [rows.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];
    id current = [NSUserDefaults.standardUserDefaults objectForKey:item[@"key"]];
    for (NSDictionary* option in item[@"options"]) {
        id value = option[@"value"];
        BOOL selected = current && [current isEqual:value];
        UIButton* row = [UIButton buttonWithType:UIButtonTypeSystem];
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        row.backgroundColor = selected ? [PESLime() colorWithAlphaComponent:0.22] : [UIColor colorWithWhite:1 alpha:0.07];
        row.layer.cornerRadius = 11; row.contentEdgeInsets = UIEdgeInsetsMake(12 * uiScale, 14 * uiScale, 12 * uiScale, 14 * uiScale);
        [row setTitle:[NSString stringWithFormat:@"%@  %@", selected ? @"✓" : @"○", option[@"title"]] forState:UIControlStateNormal];
        [row setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        row.titleLabel.font = [UIFont systemFontOfSize:17 * uiScale weight:selected ? UIFontWeightBold : UIFontWeightMedium];
        [row addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
            [page dismissViewControllerAnimated:YES completion:^{
                [self applyLauncherSettingValue:value item:item category:category];
            }];
        }] forControlEvents:UIControlEventTouchUpInside];
        [rows addArrangedSubview:row]; [row.heightAnchor constraintGreaterThanOrEqualToConstant:54 * uiScale].active = YES;
    }
    UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"Fechar" forState:UIControlStateNormal]; [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction* action) {
        [page dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:close];
    [self presentViewController:page animated:!_swappingPage completion:nil];
}

// The key manager: who the key is for, when it runs out and how many days are left,
// judged by network time when the key expires (device clock when offline).
- (void)showKeyManager
{
    if (!self.isViewLoaded || !self.view.window || self.presentedViewController) return;
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString* path = nil, * holder = nil, * why = nil, * expires = nil;
    for (NSString* p in PESKeyCandidates()) {
        NSString* h = nil, * e = nil, * w = nil;
        if (PESCheckKeyFileAt(p, &h, &w, NSDate.distantPast, &e)) { path = p; holder = h; expires = e; break; }
        if (!why || [why hasPrefix:@"Não encontrado"]) why = w;
    }
        if (!path) { // unlocked build - channel promo
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"🔑 Canal JOJOMORTAL"
            message:@"Versão desbloqueada gratuitamente!\n\nInscreva-se no canal JOJOMORTAL no YouTube para acompanhar novidades, atualizações e novos ports."
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"▶ Inscrever-se no YouTube" style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
            NSURL* yt = [NSURL URLWithString:@"https://www.youtube.com/@jojomortal"];
            if (yt) [UIApplication.sharedApplication openURL:yt options:@{} completionHandler:nil];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Fechar" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSString* place = [path hasPrefix:docs] ? [@"em Arquivos › PES2018" stringByAppendingString:
        [[path substringFromIndex:docs.length] stringByDeletingLastPathComponent]] : path;
    void (^show)(NSDate*) = ^(NSDate* netNow) {
        if (self.presentedViewController) return;
        NSDate* now = netNow ?: [NSDate date];
        NSString* expiryLine = @"Sem expiração ♾️";
        NSString* daysLine = @"Vitalícia";
        BOOL ok = YES;
        if (![expires isEqualToString:@"never"]) {
            NSDateFormatter* f = [NSDateFormatter new];
            f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            f.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
            f.dateFormat = @"yyyy-MM-dd";
            NSDate* end = [[f dateFromString:expires] dateByAddingTimeInterval:86400];   // usable all of that day
            NSDateFormatter* th = [NSDateFormatter new];
            th.locale = [NSLocale localeWithLocaleIdentifier:@"th_TH"];
            th.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierBuddhist];
            th.dateFormat = @"d MMMM yyyy";
            expiryLine = [NSString stringWithFormat:@"%@ (%@)", [th stringFromDate:[f dateFromString:expires]], expires];
            const double left = end ? [end timeIntervalSinceDate:now] : -1;
            ok = left > 0;
            if (!ok) daysLine = @"Expirada ❌";
            else if (left < 86400) daysLine = @"Hoje é o último dia ⚠️";
            else daysLine = [NSString stringWithFormat:@"Restam %ld dia(s)%@", (long)ceil(left / 86400.0),
                             left < 7 * 86400 ? @" ⚠️" : @""];
        }
        NSString* message = [NSString stringWithFormat:
            @"Status: %@\nDono: %@\nExpira em: %@\nDias restantes: %@\nVerificação: %@\nLocal do arquivo: %@\n\nSE INSCREVA NO CANAL JOJOMORTAL NO YOUTUBE",
            ok ? @"✓ Ativada" : @"✗ Inválida", holder, expiryLine, daysLine,
            netNow ? @"Hora online" : @"Relógio do aparelho (offline)", place];
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"🔑 Canal JOJOMORTAL"
            message:message preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Colar novo código" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) { [self pasteKeyCode]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Selecionar novo arquivo" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction*) { [self chooseKey]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Remover chave" style:UIAlertActionStyleDestructive
            handler:^(UIAlertAction*) { [self confirmDeleteKey]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Fechar" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    };
    if ([expires isEqualToString:@"never"]) show(nil);
    else PESNetworkTime(show);
}

- (void)confirmDeleteKey
{
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Remover chave?"
        message:@"O arquivo da chave será removido do aparelho"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Excluir" style:UIAlertActionStyleDestructive handler:^(UIAlertAction*) {
        for (NSString* p in PESKeyCandidates()) [NSFileManager.defaultManager removeItemAtPath:p error:nil];
        self->_status.text = @"🔑 Chave removida";
        self->_status.hidden = NO;
        [self relayoutSmoothly];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// PLAY needs JOJOMORTAL.key (license.h). Without a good one, say why and offer to add it.
- (void)askForKey:(NSString*)why
{
    if (self.presentedViewController) return;
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Chave necessária"
        message:[NSString stringWithFormat:@"%@\n\nSE INSCREVA NO CANAL JOJOMORTAL NO YOUTUBE", why ?: @"Arquivo de chave não encontrado"]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Colar código" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction*) { [self pasteKeyCode]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Selecionar arquivo" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction*) { [self chooseKey]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Fechar" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)pasteKeyCode
{
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Colar código"
        message:@"Cole o código começando com PES18-" preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField* field) {
        field.placeholder = @"PES18-…";
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        if ([UIPasteboard.generalPasteboard.string hasPrefix:@"PES18-"]) field.text = UIPasteboard.generalPasteboard.string;
    }];
    __weak UIAlertController* weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
        NSString* holder = nil, * why = nil;
        if (PESSaveKeyCode(weakAlert.textFields.firstObject.text ?: @"", &holder, &why))
            self->_status.text = [NSString stringWithFormat:@"🔑 Ativado · %@ · Pressione JOGAR", holder];
        else
            self->_status.text = why ?: @"Código inválido";
        self->_status.hidden = NO;
        [self relayoutSmoothly];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)chooseKey
{
    _pickingKey = true;
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.data", @"public.text"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)chooseMods
{
    if (g_started.load() || g_installing.load()) return;
    _pickingMods = true;
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.data"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    // This runs again whenever a full-screen page (settings, file picker) is
    // closed. Fading the launcher in each time made it flash, and a second
    // display link doubled every tick: do both only the first time.
    if (_tick) { [self startWhenFilesAreThere]; return; }
    _tick = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    if (!_launcher.hidden) {
        _launcher.alpha = 0.0; _launcher.transform = CGAffineTransformMakeScale(1.015, 1.015);
        [UIView animateWithDuration:0.55 delay:0 usingSpringWithDamping:0.88 initialSpringVelocity:0.25 options:UIViewAnimationOptionAllowUserInteraction animations:^{ self->_launcher.alpha = 1.0; self->_launcher.transform = CGAffineTransformIdentity; } completion:nil];
    }
    if (@available(iOS 15.0, *)) _tick.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
    [_tick addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [self startLauncherMusic];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(launcherMusicSettingChanged)
                                               name:NSUserDefaultsDidChangeNotification object:nil];
    [self startWhenFilesAreThere];
    [self checkForUpdateOnce];
}

// ---- in-app update check ---------------------------------------------------------
// On launch, read a small public manifest (updates.json) and, if it names a build
// newer than this one, offer a one-tap link to the latest IPA. iOS cannot replace
// the app's own signed code, so the install still goes through ESign; this only
// tells the player an update exists and where to get it.
- (void)checkForUpdateOnce
{
    static BOOL done = NO;
    if (done) return;
    done = YES;
    [self checkForUpdate:NO];   // automatic launch check: silent unless an update exists
}

// Tapped the launcher's "⟳ อัพเดท" button.
- (void)checkForUpdateTapped
{
    [self checkForUpdate:YES];  // manual check: always report the result to the player
}

// Show / hide a centered "checking for update" notice over the current screen.
- (void)showUpdateCheckingNotice:(BOOL)show
{
    if (show) {
        if (_updateCheckOverlay) return;
        UIView* host = self.view;
        UIView* box = [[UIView alloc] initWithFrame:CGRectZero];
        box.backgroundColor = [PESThemeBG() colorWithAlphaComponent:0.95];
        box.layer.cornerRadius = 16;
        box.layer.borderWidth = 1.2;
        box.layer.borderColor = PESCardBorder().CGColor;
        box.alpha = 0.0;

        UIActivityIndicatorView* spin = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        spin.color = UIColor.whiteColor;
        [spin startAnimating];

        UILabel* label = [UILabel new];
        label.text = @"Verificando atualizações…";
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];

        UIStackView* stack = [[UIStackView alloc] initWithArrangedSubviews:@[spin, label]];
        stack.axis = UILayoutConstraintAxisHorizontal;
        stack.alignment = UIStackViewAlignmentCenter;
        stack.spacing = 12;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [box addSubview:stack];
        box.translatesAutoresizingMaskIntoConstraints = NO;
        [host addSubview:box];
        [NSLayoutConstraint activateConstraints:@[
            [box.centerXAnchor constraintEqualToAnchor:host.centerXAnchor],
            [box.centerYAnchor constraintEqualToAnchor:host.centerYAnchor],
            [stack.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:22],
            [stack.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-22],
            [stack.topAnchor constraintEqualToAnchor:box.topAnchor constant:16],
            [stack.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-16],
        ]];
        _updateCheckOverlay = box;
        [UIView animateWithDuration:0.2 animations:^{ box.alpha = 1.0; }];
    } else {
        UIView* box = _updateCheckOverlay;
        _updateCheckOverlay = nil;
        if (!box) return;
        [UIView animateWithDuration:0.2 animations:^{ box.alpha = 0.0; }
                         completion:^(BOOL f){ [box removeFromSuperview]; }];
    }
}

- (void)checkForUpdate:(BOOL)manual
{
    if (_updateChecking) return;
    _updateChecking = true;
    [self showUpdateCheckingNotice:YES];
    NSURL* manifest = [NSURL URLWithString:
        [kStoreBase stringByAppendingString:@"updates.json"]];
    if (!manifest) {
        _updateChecking = false;
        [self showUpdateCheckingNotice:NO];
        if (manual) [self showUpdateResultMessage:@"Falha ao verificar atualizações. Tente novamente"];
        return;
    }
    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.timeoutIntervalForRequest = 12.0;
    NSURLSession* session = [NSURLSession sessionWithConfiguration:cfg];
    __weak PESViewController* weakSelf = self;
    NSURLSessionDataTask* task = [session dataTaskWithURL:manifest
        completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            // Parse off the network thread, then act on the main thread.
            NSInteger latest = 0;
            NSString* ver = @"", *notes = @"", *url = @"";
            BOOL ok = NO;
            if (data && !error) {
                id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([obj isKindOfClass:NSDictionary.class]) {
                    NSDictionary* m = (NSDictionary*)obj;
                    latest = [m[@"latest_build"] integerValue];
                    ver = [m[@"version"] isKindOfClass:NSString.class] ? m[@"version"] : @"";
                    notes = [m[@"notes"] isKindOfClass:NSString.class] ? m[@"notes"] : @"";
                    url = [m[@"url"] isKindOfClass:NSString.class] ? m[@"url"] : @"";
                    ok = (latest > 0);
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                PESViewController* s = weakSelf;
                if (!s) return;
                s->_updateChecking = false;
                [s showUpdateCheckingNotice:NO];
                if (!ok) {
                    if (manual) [s showUpdateResultMessage:@"Falha ao verificar atualizações. Verifique sua internet"];
                    return;
                }
                const NSInteger current = [[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] integerValue];
                if (latest <= current) {
                    if (manual) [s showUpdateResultMessage:@"Você já está na última versão ✓"];
                    return;
                }
                if (!manual) {
                    NSString* skip = [NSUserDefaults.standardUserDefaults stringForKey:@"update_skip_build"];
                    if (skip && skip.integerValue == latest) return;  // honoured only for the silent launch check
                }
                [s showUpdateAlertForBuild:latest version:ver notes:notes url:url];
            });
        }];
    [task resume];
}

// A small informational alert for the manual check (up to date / failed).
- (void)showUpdateResultMessage:(NSString*)message
{
    UIAlertController* a = [UIAlertController alertControllerWithTitle:@"Verificar atualizações"
                                                              message:message
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    UIViewController* top = self;
    while (top.presentedViewController) top = top.presentedViewController;
    [top presentViewController:a animated:YES completion:nil];
}

- (void)showUpdateAlertForBuild:(NSInteger)build version:(NSString*)version notes:(NSString*)notes url:(NSString*)url
{
    NSString* head = version.length ? [NSString stringWithFormat:@"Versão %@ (build %ld)", version, (long)build]
                                    : [NSString stringWithFormat:@"build %ld", (long)build];
    NSString* message = notes.length ? [NSString stringWithFormat:@"%@\n\n%@", head, notes] : head;
    UIAlertController* a = [UIAlertController alertControllerWithTitle:@"Nova atualização disponível 🎉"
                                                              message:message
                                                       preferredStyle:UIAlertControllerStyleAlert];
    NSURL* link = url.length ? [NSURL URLWithString:url] : nil;
    if (link) {
        [a addAction:[UIAlertAction actionWithTitle:@"Baixar" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction* _) {
                [UIApplication.sharedApplication openURL:link options:@{} completionHandler:nil];
            }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"Ignorar esta versão" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction* _) {
            [NSUserDefaults.standardUserDefaults setObject:[NSString stringWithFormat:@"%ld", (long)build]
                                                    forKey:@"update_skip_build"];
        }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Mais tarde" style:UIAlertActionStyleCancel handler:nil]];

    UIViewController* top = self;
    while (top.presentedViewController) top = top.presentedViewController;
    [top presentViewController:a animated:YES completion:nil];
}

- (void)chooseGameImage
{
    if (g_installing.load() || g_importingDisc.load() || g_started.load()) return;
    // Keep a previous installation error visible if the picker is cancelled.
    // A newly copied ISO clears the flag in documentPicker:didPickDocumentsAtURLs:.
    _playRequested = false;
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.iso-image", @"public.data"]
        inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;   // the pieces of a split image are picked together
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController*)controller didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls
{
    if (_pickingKey)
    {
        _pickingKey = false;
        NSURL* picked = urls.firstObject;
        NSString* holder = nil, * why = nil;
        if (picked && PESCheckKeyFile(picked.path, &holder, &why)) {
            NSString* target = PESKeyCandidates().firstObject;   // Documents/JOJOMORTAL.key
            [NSFileManager.defaultManager removeItemAtPath:target error:nil];
            [NSFileManager.defaultManager copyItemAtPath:picked.path toPath:target error:nil];
            _status.text = [NSString stringWithFormat:@"🔑 Ativado · %@", holder];
            [self relayoutSmoothly];
        } else {
            _status.text = why ?: @"Arquivo de chave inválido";
        }
        _status.hidden = NO;
        return;
    }
    if (_pickingSaves)
    {
        _pickingSaves = false;
        // The picker is still dismissing; present the progress alert after it.
        dispatch_async(dispatch_get_main_queue(), ^{ [self installPickedSaves:urls]; });
        return;
    }
    if (_pickingMods)
    {
        _pickingMods = false;
        // Picked mods go through the same import as the patch store: a .zip or an
        // Xbox CON package is unpacked into Mods, a plain .cpk is moved there.
        std::filesystem::path ext = std::filesystem::path(g_modsFolder).parent_path();
        const std::string inbox = (ext / "PatchInbox").string(), saves = (ext / "saves").string();
        const std::string mods = g_modsFolder;
        MakeFolder(inbox); MakeFolder(mods); MakeFolder(saves);
        NSFileManager* fm = NSFileManager.defaultManager;
        NSUInteger copied = 0;
        for (NSURL* modURL in urls)
        {
            BOOL scoped = [modURL startAccessingSecurityScopedResource];
            NSString* target = UniqueImportDestination([NSString stringWithUTF8String:inbox.c_str()],
                                                       modURL.lastPathComponent);
            NSError* copyError = nil;
            if ([fm moveItemAtURL:modURL toURL:[NSURL fileURLWithPath:target] error:&copyError] ||
                [fm copyItemAtURL:modURL toURL:[NSURL fileURLWithPath:target] error:&copyError]) copied++;
            else LOGW("ios: could not import MOD %s: %s", modURL.lastPathComponent.UTF8String,
                     copyError.localizedDescription.UTF8String);
            if (scoped) [modURL stopAccessingSecurityScopedResource];
        }
        if (!copied) return;
        UIAlertController* busy = [UIAlertController alertControllerWithTitle:@"Extraindo e instalando MOD…"
            message:[NSString stringWithFormat:@"%lu arquivo(s) · Arquivos grandes podem demorar", (unsigned long)copied]
            preferredStyle:UIAlertControllerStyleAlert];
        dispatch_async(dispatch_get_main_queue(), ^{ [self presentViewController:busy animated:YES completion:nil]; });
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            std::string report;
            install::PatchFolders folders{ inbox, mods, saves };
            const int imported = install::ImportPatches(folders, report);
            std::string repairReport;
            install::RepairModPackages(mods, saves, repairReport);
            install::MergeDpFileLists(mods, repairReport);
            LOGI("ios: mod picker imported %d:\n%s%s", imported, report.c_str(), repairReport.c_str());
            dispatch_async(dispatch_get_main_queue(), ^{
                [busy dismissViewControllerAnimated:YES completion:^{
                    if (imported > 0)
                        [self patchAlert:@"MOD / PATCH instalado ✓"
                                 message:@"Salvo em PES2018/Mods · Reinicie o app se o jogo estiver aberto"];
                    else
                        [self patchAlert:@"Falha na importação"
                                 message:@"Arquivo inválido (.cpk, .zip ou pacote Xbox)"];
                }];
            });
        });
        return;
    }
    NSURL* source = urls.firstObject;
    if (urls.count > 1) {
        // The pieces of a split image: move the imported copies side by side into Downloads
        // (a rename, not a copy) and install from piece 1. They are read as one image.
        NSFileManager* fm = NSFileManager.defaultManager;
        NSString* folder = [NSString stringWithUTF8String:g_downloadsFolder.c_str()];
        [fm createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
        source = nil;
        for (NSURL* piece in urls) {
            NSString* target = [folder stringByAppendingPathComponent:piece.lastPathComponent];
            [fm removeItemAtPath:target error:nil];
            if (![fm moveItemAtPath:piece.path toPath:target error:nil]) continue;
            std::vector<std::filesystem::path> pieces;
            if (install::SplitImageParts(std::filesystem::path(target.fileSystemRepresentation), pieces))
                source = [NSURL fileURLWithPath:target];
        }
        if (!source) {
            _status.text = @"Arquivo dividido incompleto: precisa da parte 1 e de todas as partes em sequência";
            _status.hidden = NO;
            return;
        }
    }
    if (!source || g_importingDisc.exchange(true)) return;
    _playRequested = false; // importing a disc installs it; PLAY GAME starts it later
    g_installFailed.store(false);

    // UIDocumentPickerModeImport has already placed an app-owned copy in the
    // document import area. Use that URL directly: copying it again into
    // Documents/Downloads duplicates a multi-GB ISO and needlessly exhausts
    // the app container. The installer reads this imported copy in place.
    NSString* sourcePath = source.path;
    BOOL regularFile = NO;
    BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:sourcePath isDirectory:&regularFile];
    if (!exists || regularFile) {
        g_importingDisc.store(false);
        _status.text = @"Arquivo ISO não encontrado ou inválido";
        _status.hidden = NO;
        [_game bringSubviewToFront:_status];
        return;
    }
    g_selectedDiscImage = sourcePath.UTF8String ?: "";
    g_installFailed.store(false);
    _status.text = [NSString stringWithFormat:@"%@ selecionado\\nVerificando e instalando sem duplicar a ISO...", source.lastPathComponent];
    _status.hidden = NO;
    [_game bringSubviewToFront:_status];
    g_importingDisc.store(false);
    [self startWhenFilesAreThere];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController*)controller
{
    // Reset the MOD-picker mode on cancellation. Otherwise the next ISO
    // selection is incorrectly routed through the MOD import branch.
    _pickingKey = false;
    _pickingSaves = false;
    if (_pickingMods) {
        _pickingMods = false;
        _status.text = @"Seleção de MOD cancelada";
        _status.hidden = NO;
        [_game bringSubviewToFront:_status];
    }
}

- (void)startWhenFilesAreThere
{
    // Do not auto-install an older image or replace launcher state while a
    // multi-gigabyte document-picker import is still copying in the background.
    if (g_importingDisc.load()) return;
    // Hold game start while patch archives are being unpacked (tick() refreshes
    // the notice and calls here again once g_repairingPatches clears).
    if (g_repairingPatches.load())
    {
        _launcher.hidden = NO;
        _touch.hidden = YES;
        std::lock_guard lock(g_repairLock);
        _status.hidden = NO;
        _status.text = [NSString stringWithUTF8String:g_repairText.c_str()];
        [_downloadPanel bringSubviewToFront:_status];
        return;
    }
    if (IsGameInstalled())
    {
        if (!_playRequested)
        {
            _launcher.hidden = NO;
            _touch.hidden = YES;
            _chooseISO.hidden = YES;
            _downloadMainButton.hidden = YES;
            _downloadBackupButton.hidden = YES;
            _downloadURLButton.hidden = YES;
            if (_playButton.hidden) { _playButton.hidden = NO; [self relayoutSmoothly]; }
            [_waitForFiles invalidate]; _waitForFiles = nil;
            _status.text = @"🟢 Jogo pronto · Pressione JOGAR para iniciar";
            _status.textColor = [UIColor colorWithRed:0.35 green:1.0 blue:0.48 alpha:1.0];
            _status.hidden = NO;
            [_downloadPanel bringSubviewToFront:_status];
            return;
        }
        // Keep the launcher visible while the renderer boots. Hiding it here
        // exposed the CAMetalLayer's black clear colour whenever Vulkan/XEX
        // startup stalled, leaving the player with no feedback and no way back.
        // The first confirmed presenter status ("Running on ...") hides it in tick().
        _launcher.hidden = NO;
        _touch.hidden = YES;
        _chooseISO.hidden = YES;
        [_waitForFiles invalidate];
        _waitForFiles = nil;
        _status.text = ios::l10n::Tr(ios::l10n::msg::kLoading);
        _status.hidden = NO;
        [self stopLauncherMusic];
        if (!g_started.exchange(true))
        {
            _statusGone = false;
            android::SetStatus("Starting game...");
            if (!StartGameThread())
            {
                g_started.store(false);
                _status.text = ios::l10n::Tr(ios::l10n::msg::kThreadFail);
            }
        }
        return;
    }
    if (g_installFailed.load())
    {
        std::lock_guard lock(g_installLock);
        _launcher.hidden = NO; _touch.hidden = YES; _chooseISO.hidden = NO;
        _status.hidden = NO;
        _status.text = [NSString stringWithUTF8String:g_installText.c_str()];
        [_game bringSubviewToFront:_status];
        return;
    }
    if (g_installing.load())
    {
        std::lock_guard lock(g_installLock);
        // The status label belongs to the launcher download panel. Never hide
        // its parent during installation: doing so leaves the CAMetalLayer's
        // black background as the only visible content (the original black
        // screen on cold launch when an ISO is present).
        _launcher.hidden = NO;
        _touch.hidden = YES;
        _downloadStatus.hidden = NO;
        _downloadStatus.text = [NSString stringWithUTF8String:g_installText.c_str()];
        [_downloadPanel bringSubviewToFront:_downloadStatus];
        LOGI("ios: launcher kept visible during ISO installation");
        return;
    }
    const std::string image = FindDiscImage();
    if (!image.empty())
    {
        g_installing.store(true);
        {
            std::lock_guard lock(g_installLock);
            g_installText = ios::l10n::T(ios::l10n::msg::kInstalling);
        }
        // Show the launcher while auto-installing. The progress/status view
        // is nested inside _downloadPanel, which itself is inside _launcher.
        // Hiding _launcher here made startup appear completely black.
        _launcher.hidden = NO;
        _touch.hidden = YES;
        _downloadProgress.progress = 0.0f;
        _downloadStatus.hidden = NO;
        _downloadStatus.text = @"Preparando instalação do arquivo ISO…";
        [_downloadPanel bringSubviewToFront:_downloadStatus];
        LOGI("ios: auto-install started; launcher remains visible");
        if (!_waitForFiles)
            _waitForFiles = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self
                                                           selector:@selector(startWhenFilesAreThere)
                                                           userInfo:nil repeats:YES];
        [UIApplication.sharedApplication setIdleTimerDisabled:YES];
        std::thread([image] {
            std::string error;
            LOGI("ios: installing from %s", image.c_str());
            const bool ok = install::InstallFrom(image, error, &InstallReport, nullptr);
            // Remove the imported ISO only after the installer reports success.
            if (ok) {
                RemoveInstalledDiscImage(image);
                g_selectedDiscImage.clear();
            }
            else
            {
                std::lock_guard lock(g_installLock);
                g_installText = std::string(ios::l10n::T(ios::l10n::msg::kInstallFailed)) + error +
                                ios::l10n::T(ios::l10n::msg::kInstallFailedTail);
            }
            // Success: the next check finds default.xex and starts the game.
            // Failure: the message stays, and the image is not tried again until the app restarts.
            g_installing.store(false);
            if (!ok) g_installFailed.store(true);
        }).detach();
        _downloadStatus.text = @"Preparando instalação do arquivo ISO…";
        return;
    }
    _launcher.hidden = NO;
    _touch.hidden = YES;
    _chooseISO.hidden = YES;
    // PES 2018 has no download links: these stay hidden (the install page is in the panel).
    _downloadMainButton.hidden = YES;
    _downloadBackupButton.hidden = YES;
    _downloadURLButton.hidden = YES;
    // This runs on every poll while no game is found: relayout only when PLAY changes,
    // or the launcher is redrawn twice a second and flickers.
    if (!_playButton.hidden) { _playButton.hidden = YES; [self relayoutSmoothly]; }
    _status.text = @"🔴 Jogo não encontrado · Selecione ou importe a ISO";
    _status.textColor = UIColor.whiteColor;
    _status.hidden = NO;
    [_downloadPanel bringSubviewToFront:_status];
    if (!_waitForFiles)
        _waitForFiles = [NSTimer scheduledTimerWithTimeInterval:2.0 target:self
                                                       selector:@selector(startWhenFilesAreThere)
                                                       userInfo:nil repeats:YES];
}

// Once a display frame: the pads, and the status line until the game draws.
- (void)tick
{
    [self pollControllers];
    // While patch archives unpack on the background thread, keep the notice fresh
    // on the launcher; the moment it finishes, pick up where startup left off
    // (show PLAY, or start the game if the player already tapped PLAY).
    {
        const bool repairing = g_repairingPatches.load();
        if (repairing)
        {
            std::lock_guard lock(g_repairLock);
            _launcher.hidden = NO;
            _status.hidden = NO;
            _status.text = [NSString stringWithUTF8String:g_repairText.c_str()];
            [_downloadPanel bringSubviewToFront:_status];
            _wasRepairing = true;
            return;
        }
        if (_wasRepairing)
        {
            _wasRepairing = false;
            [self startWhenFilesAreThere];
        }
    }
    if (_thermalHUD) _thermalHUD.hidden = !(g_started.load() && [NSUserDefaults.standardUserDefaults boolForKey:@"show_fps"]);
    // The floating ball rides along during a running match and sits on top.
    if (_ball) {
        const BOOL showBall = g_started.load() && _playRequested && _statusGone &&
                              [NSUserDefaults.standardUserDefaults boolForKey:@"show_ball"];
        if (_ball.hidden != !showBall) _ball.hidden = !showBall;
        // Only reorder the view on the hidden->shown change, not every frame:
        // a per-frame bringSubviewToFront dirties the layer tree 60x/s and makes
        // dragging the ball stutter.
        if (showBall && !_ballShown) [_game bringSubviewToFront:_ball];
        _ballShown = showBall;
    }
    if (_thermalHUD && g_started.load() && CACurrentMediaTime() - _fpsShown > 0.5)
    {
        _fpsShown = CACurrentMediaTime();
        const android::Stats stats = android::GetStats();
        // Refresh performance and memory readings twice per second.
        [_thermalHUD updateFPS:stats.fps thermalState:NSProcessInfo.processInfo.thermalState];
        [_game bringSubviewToFront:_thermalHUD];
    }
    if (_statusGone) return;
    const std::string status = android::Status();
    if (status.rfind("Game frame ready:", 0) == 0)
    {
        // Do not reveal a blank surface: the presenter sets this only after
        // vkQueuePresentKHR accepts the first real game image.
        _launcher.hidden = YES;
        _touch.hidden = NO;
        _status.hidden = YES;
        _statusGone = true;
        LOGI("ios: first game frame confirmed; launcher dismissed");
    }
    else if (!status.empty())
    {
        _status.hidden = NO;
        _status.text = [NSString stringWithUTF8String:status.c_str()];
        [_game bringSubviewToFront:_status];
    }
}

- (void)pollControllers
{
    NSArray<GCController*>* controllers = GCController.controllers;
    // Two players on one phone: with "pad_player2" on, the touch controls
    // stay player 1 and the first controller is player 2 (the game's
    // controller 2), so it can pick the other team. Off, a controller takes
    // over from the touch controls as player 1. Two controllers are always
    // players 1 and 2.
    const bool padIsPlayer2 = [NSUserDefaults.standardUserDefaults boolForKey:@"pad_player2"];
    const uint32_t first = padIsPlayer2 ? 1 : 0;
    uint32_t user = first;
    for (GCController* controller in controllers)
    {
        GCExtendedGamepad* g = controller.extendedGamepad;
        if (!g || user >= 4) continue;
        android::input::Pad pad;
        namespace b = android::input;
        auto set = [&](bool on, uint16_t bit) { if (on) pad.buttons |= bit; };
        set(g.buttonA.pressed, b::kA);
        set(g.buttonB.pressed, b::kB);
        set(g.buttonX.pressed, b::kX);
        set(g.buttonY.pressed, b::kY);
        set(g.leftShoulder.pressed, b::kLeftShoulder);
        set(g.rightShoulder.pressed, b::kRightShoulder);
        set(g.dpad.up.pressed, b::kDpadUp);
        set(g.dpad.down.pressed, b::kDpadDown);
        set(g.dpad.left.pressed, b::kDpadLeft);
        set(g.dpad.right.pressed, b::kDpadRight);
        set(g.buttonMenu.pressed, b::kStart);
        set(g.buttonOptions && g.buttonOptions.pressed, b::kBack);
        set(g.leftThumbstickButton && g.leftThumbstickButton.pressed, b::kLeftThumb);
        set(g.rightThumbstickButton && g.rightThumbstickButton.pressed, b::kRightThumb);
        auto axis = [](float v) { return int16_t(std::lround(std::max(-1.0f, std::min(1.0f, v)) * 32767.0f)); };
        pad.leftX = axis(g.leftThumbstick.xAxis.value);
        pad.leftY = axis(g.leftThumbstick.yAxis.value);
        pad.rightX = axis(g.rightThumbstick.xAxis.value);
        pad.rightY = axis(g.rightThumbstick.yAxis.value);
        pad.leftTrigger = uint8_t(std::lround(g.leftTrigger.value * 255.0f));
        pad.rightTrigger = uint8_t(std::lround(g.rightTrigger.value * 255.0f));
        android::input::SetHardwarePad(user, pad);
        user++;
    }
    // Connected or not is only told on a change: input.cpp logs every call,
    // and once a display frame filled the log with "pad gone" lines.
    for (uint32_t u = 0; u < 4; u++)
    {
        const bool connected = u >= first && u < user;
        if (connected != _padConnected[u])
        {
            _padConnected[u] = connected;
            android::input::SetHardwarePadConnected(u, connected);
        }
    }
    // The on-screen controls give way to a real pad.
    // Keep them hidden on the launcher and until the first real game frame is presented.
    // A connected hardware controller still hides the touch controls — except
    // while the game is on a TV, where the phone itself is the gamepad.
    const BOOL hide = (!padIsPlayer2 && user > 0 && !_onTV) || !_playRequested || !g_started.load() || !_statusGone;
    if (_touch.hidden != hide) _touch.hidden = hide;
}
@end

// ---- the application ------------------------------------------------------------
@interface PESAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow* window;
@end

@implementation PESAppDelegate
- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)options
{
    // Documents is what the Files app shows: the game, the log, the switches.
    // Application Support holds the caches; Caches is scratch.
    android::Paths paths;
    paths.external = Folder(NSDocumentDirectory);
    paths.files = Folder(NSApplicationSupportDirectory) + "/pes18";
    paths.cache = Folder(NSCachesDirectory);
    MakeFolder(paths.files);
    // Documents is exposed by iOS as On My iPhone/PES2018 when file sharing
    // is enabled. Keep all user-managed content in this visible root.
    const std::string legacyGame = paths.external + "/game";
    g_gameFolder = paths.external + "/Game";
    g_downloadsFolder = paths.external + "/Downloads";
    g_modsFolder = paths.external + "/Mods";
    g_logsFolder = paths.external + "/Logs";
    MakeFolder(paths.external);
    MakeFolder(g_downloadsFolder);
    MakeFolder(g_modsFolder);
    MakeFolder(g_logsFolder);
    // The skip list shipped in the app (mod-pack entries that hang a match,
    // cpk_watch.cpp) goes into Mods/skip.txt when there is none: one the player
    // put there or edited is never replaced.
    if (NSString* bundled = [NSBundle.mainBundle pathForResource:@"skip" ofType:@"txt"]) {
        NSString* dest = [NSString stringWithUTF8String:(g_modsFolder + "/skip.txt").c_str()];
        NSFileManager* sfm = NSFileManager.defaultManager;
        if (![sfm fileExistsAtPath:dest]) {
            NSError* skipError = nil;
            if ([sfm copyItemAtPath:bundled toPath:dest error:&skipError]) LOGI("ios: installed Mods/skip.txt from the app");
            else LOGW("ios: could not install Mods/skip.txt: %s", skipError.localizedDescription.UTF8String);
        }
    }
    // The game reads the mod overlay from PES17_MOD_DIR (files.cpp ModDir); without
    // this it fell back to Game/mods while every import wrote to PES2017/Mods, so no
    // patch ever applied. Point the overlay at the folder the imports fill.
    setenv("PES17_MOD_DIR", g_modsFolder.c_str(), 1);
    // Migrate the previous lowercase Game directory without overwriting data.
    NSFileManager* fm = NSFileManager.defaultManager;
    BOOL isDirectory = NO;
    NSString* legacyPath = [NSString stringWithUTF8String:legacyGame.c_str()];
    NSString* gamePath = [NSString stringWithUTF8String:g_gameFolder.c_str()];
    if ([fm fileExistsAtPath:legacyPath isDirectory:&isDirectory] && isDirectory &&
        ![fm fileExistsAtPath:gamePath]) {
        NSError* migrationError = nil;
        if (![fm moveItemAtPath:legacyPath toPath:gamePath error:&migrationError])
            LOGW("ios: legacy Game folder migration failed: %s", migrationError.localizedDescription.UTF8String);
    }
    MakeFolder(g_gameFolder);
    android::SetPaths(paths);

    android::OpenLogFile((g_logsFolder + "/pes18.log").c_str());
    android::CaptureStandardStreams();
    LOGI("ios: documents %s", paths.external.c_str());

    // Saves are written relative to the working directory (jni.cpp does the same).
    if (chdir(paths.external.c_str()) != 0) LOGW("ios: could not change directory to the documents");
    install::SetGameFolder(g_gameFolder);
    ios::remote::Install();

    // Patches the player drops into PES2017/Inbox: a content package (an edit
    // save) becomes a save, anything else (a .cpk, DpFileList.bin, a folder) goes
    // into PES2017/Mods, which the game now reads (PES17_MOD_DIR set above).
    // Older builds advertised Mods/Inbox and scanned Documents/patches, so sweep
    // those too -- so a patch already dropped there is not stranded.
    {
        const std::string inbox = paths.external + "/Inbox";
        const std::string saves = paths.external + "/saves";
        MakeFolder(saves);
        MakeFolder(inbox);
        WriteInboxReadme(inbox);
        std::string report;
        int imported = 0;
        NSFileManager* ifm = NSFileManager.defaultManager;
        // A .zip picked with "import MOD" by an earlier build was copied into Mods
        // as-is, where the game cannot read it: hand it to the importer now.
        {
            NSString* modsDir = [NSString stringWithUTF8String:g_modsFolder.c_str()];
            for (NSString* name in [ifm contentsOfDirectoryAtPath:modsDir error:nil] ?: @[])
                if ([name.pathExtension.lowercaseString isEqualToString:@"zip"])
                    [ifm moveItemAtPath:[modsDir stringByAppendingPathComponent:name]
                                 toPath:[[NSString stringWithUTF8String:inbox.c_str()] stringByAppendingPathComponent:name] error:nil];
        }
        for (const std::string& from : { inbox, g_modsFolder + "/Inbox", paths.external + "/patches" })
        {
            if (![ifm fileExistsAtPath:[NSString stringWithUTF8String:from.c_str()]]) continue;
            install::PatchFolders folders{ from, g_modsFolder, saves };
            std::string one;
            imported += install::ImportPatches(folders, one);  // clears its own report
            report += one;
        }
        // The stale Mods/Inbox (README, imported.txt, done/) would otherwise list
        // among the mod archives now that the game reads PES2017/Mods -- remove it.
        [ifm removeItemAtPath:[NSString stringWithUTF8String:(g_modsFolder + "/Inbox").c_str()] error:nil];
        if (imported) LOGI("ios: %d patch item(s) imported:\n%s", imported, report.c_str());

        // Repair installs where patch archives are CON-wrapped: an Xbox patch ships
        // its .cpk (and DpFileList.bin) inside CON containers, and a folder import
        // copied those in raw. Unpack any still sitting in the mod tree so the game
        // reads the files inside them, not the container. This reads a few hundred
        // MB per archive, so it runs on a background thread; the game start is
        // gated on g_repairingPatches (tick / startWhenFilesAreThere) until done.
        g_repairingPatches.store(true);
        {
            std::lock_guard lock(g_repairLock);
            g_repairText = "Preparando patch…";
        }
        const std::string modsFolder = g_modsFolder;
        const std::string savesFolder = saves;
        std::thread([modsFolder, savesFolder] {
            // Unfinished patch downloads (patch-*.part, full size but partly
            // empty) left by a killed or failed download: in PatchInbox, and
            // ones an older build swept into Mods. They are never a patch.
            {
                namespace fs = std::filesystem;
                const fs::path mods(modsFolder);
                for (const fs::path& dir : { mods.parent_path() / "PatchInbox", mods })
                {
                    std::error_code dec;
                    for (const auto& e : fs::directory_iterator(dir, dec))
                    {
                        const std::string n = e.path().filename().string();
                        if (n.rfind("patch-", 0) == 0 && e.path().extension() == ".part")
                        {
                            std::error_code rec;
                            if (fs::remove(e.path(), rec)) LOGI("patches: removed unfinished download %s", n.c_str());
                        }
                    }
                }
            }
            std::string repairReport;
            auto progress = [](int done, int total, const std::string& name) {
                std::lock_guard lock(g_repairLock);
                if (total <= 0) { g_repairText = "Preparando patch…"; return; }
                char buf[192];
                std::snprintf(buf, sizeof buf, "Extraindo patch %d/%d%s%s", done + (done < total ? 1 : 0), total,
                              name.empty() ? "" : " · ", name.c_str());
                g_repairText = buf;
            };
            const int repaired = install::RepairModPackages(modsFolder, savesFolder, repairReport, progress);
            if (repaired) LOGI("ios: repaired %d stray content package(s):\n%s", repaired, repairReport.c_str());
            // Several mods may each ship a DpFileList.bin (the extra data packs
            // to load); only one would be read, so join them before the game starts.
            std::string mergeReport;
            install::MergeDpFileLists(modsFolder, mergeReport);
            g_repairingPatches.store(false);
        }).detach();
    }
    // Retain the download coordinator from process launch so background-session
    // restoration can be wired here without tying its lifetime to a view controller.
    [PESDownloadManager sharedManager];

    ApplyUserSettings();   // first: it registers the defaults BackupSaves reads
    ObserveThermalState(); // live iOS thermal updates feed dynamic resolution during play
    BackupSaves(paths.external + "/saves", paths.external + "/backups");
    android::perf::ApplyMemoryDefaults();
    ios::detail::SetRunning(true);

    // The window is made by the scene (PESSceneDelegate): iOS 27 stops an app
    // built with its SDK at launch if it has no scene, before any of this runs.
    application.idleTimerDisabled = YES;
    return YES;
}

// iOS calls this when a background URLSession has events to deliver after
// the process was suspended or relaunched. Retain the completion until the
// session delegate confirms that all queued events have been delivered.
- (void)application:(UIApplication *)application
handleEventsForBackgroundURLSession:(NSString *)identifier
  completionHandler:(void (^)(void))completionHandler
{
    if ([identifier isEqualToString:@"com.jpc.pes2018.game-download"]) {
        [[PESDownloadManager sharedManager] setBackgroundEventsCompletionHandler:completionHandler];
    } else if (completionHandler) {
        completionHandler();
    }
}

- (UISceneConfiguration*)application:(UIApplication*)application
    configurationForConnectingSceneSession:(UISceneSession*)session
                                   options:(UISceneConnectionOptions*)options
{
    // A TV plugged in over HDMI (or AirPlay) connects as an external-display
    // scene: give it its own delegate that shows only the game on the TV.
    BOOL external = [session.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
    if (@available(iOS 16.0, *)) {} else
        external = external || [session.role isEqualToString:@"UIWindowSceneSessionRoleExternalDisplay"];
    UISceneConfiguration* config = [[UISceneConfiguration alloc] initWithName:(external ? @"External" : @"Default")
                                                                  sessionRole:session.role];
    config.delegateClass = NSClassFromString(external ? @"PESExternalSceneDelegate" : @"PESSceneDelegate");
    return config;
}

- (void)applicationWillResignActive:(UIApplication*)application
{
    // Pause on leave (Settings): START first, so a notification or Control
    // Centre does not cost a goal, then hold the frames once the game has
    // had a few to see it. Only while the ball is in play (the possession
    // tracker knows who has it): START during a match's walk-out skips the
    // intro, and a skip in the middle of its loading left the pitch empty with
    // the spinner turning for good. Anywhere else the frames are just held.
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"pause_on_leave"] && android::Started() &&
        ios::possession::Mine(true) >= 0)
    {
        LOGI("ios: leaving during play: START, then pause");
        [PESTouchControls tapStart];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive)
            {
                ios::detail::SetPaused(true);
                android::audio::SetMuted(true);
            }
        });
        return;
    }
    ios::detail::SetPaused(true);
    android::audio::SetMuted(true);
}

// Into the background: pause at once whatever the leave path above chose,
// and let the batch the GPU thread is in finish, so nothing is sent to the GPU
// once the app is in the background (iOS takes the device away for that).
- (void)applicationDidEnterBackground:(UIApplication*)application
{
    ios::detail::SetPaused(true);
    android::audio::SetMuted(true);
    for (int i = 0; i < 40 && !gpu::Quiet(); i++) usleep(5000);
}

- (void)applicationDidBecomeActive:(UIApplication*)application
{
    ios::detail::SetPaused(false);
    android::audio::SetMuted(false);
    android::perf::RestoreMemory();
    UpdateThermalStatus(); // refresh after returning from background
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication*)application
{
    android::perf::TrimMemory(15);
}
@end

// ---- the scene: the window, and the leave/return events ---------------------------
// With a scene iOS sends these here instead of to the application delegate, so
// they are passed on to the handlers above.
@interface PESSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow* window;
@end

@implementation PESSceneDelegate
- (PESAppDelegate*)app { return (PESAppDelegate*)UIApplication.sharedApplication.delegate; }

- (void)scene:(UIScene*)scene willConnectToSession:(UISceneSession*)session
      options:(UISceneConnectionOptions*)options
{
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    if (self.app.window)   // one game: a second scene (iPad) just shows the first
    {
        self.window = self.app.window;
        return;
    }
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene*)scene];
    self.window.rootViewController = [PESViewController new];
    self.app.window = self.window;
    [self.window makeKeyAndVisible];
}

- (void)sceneWillResignActive:(UIScene*)scene { [self.app applicationWillResignActive:UIApplication.sharedApplication]; }
- (void)sceneDidEnterBackground:(UIScene*)scene { [self.app applicationDidEnterBackground:UIApplication.sharedApplication]; }
- (void)sceneDidBecomeActive:(UIScene*)scene { [self.app applicationDidBecomeActive:UIApplication.sharedApplication]; }
@end

// The TV's scene. It puts the game on the external screen and tells the phone's
// view controller to switch to "playing on TV" (keep the touch controls, show a
// note where the game was). Unplugging restores the phone.
NSString* const kPESExternalDisplayChanged = @"PESExternalDisplayChanged";

@interface PESExternalSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow* window;
@end

@implementation PESExternalSceneDelegate
- (void)scene:(UIScene*)scene willConnectToSession:(UISceneSession*)session
      options:(UISceneConnectionOptions*)options
{
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    UIWindowScene* windowScene = (UIWindowScene*)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.rootViewController = [PESExternalViewController new];
    self.window.hidden = NO;
    LOGI("ios: external display connected (%g x %g)",
         windowScene.screen.bounds.size.width, windowScene.screen.bounds.size.height);
    [NSNotificationCenter.defaultCenter postNotificationName:kPESExternalDisplayChanged
                                                      object:@YES];
}

- (void)sceneDidDisconnect:(UIScene*)scene
{
    self.window = nil;
    ios::detail::ClearExternalLayer();
    LOGI("ios: external display disconnected");
    [NSNotificationCenter.defaultCenter postNotificationName:kPESExternalDisplayChanged
                                                      object:@NO];
}
@end

int main(int argc, char* argv[])
{
    @autoreleasepool
    {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(PESAppDelegate.class));
    }
}
#endif  // PES17_ANDROID && PES17_IOS
