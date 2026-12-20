// Thai text for the iOS shell: the on-screen controls (touch.mm) and the
// first-run messages (app.mm).
//
// Thai is used when the phone's first preferred language is Thai, the same
// test the Settings app makes for Settings.bundle/th.lproj. Anything with no
// entry here stays English, so a missing line costs a word, not a crash.
//
// The English text is both the key and the fallback. Strings that more than one
// place needs live in `msg` so the key and the text cannot drift apart. The
// control names that touch.mm uses as ids (SWITCH, EDIT, ...) are not changed:
// only what is drawn goes through Tr().
//
// Thai letters need a font that has them. A CATextLayer given a plain font does
// not fall back to another one, so touch.mm draws Thai in Thonburi (an iOS
// system font); see Put() there. UILabel falls back by itself.
#pragma once

#import <Foundation/Foundation.h>

#include <string>
#include <unordered_map>

namespace ios::l10n
{
    namespace msg
    {
        // app.mm: the status line before the game draws.
        inline constexpr const char* kLoading = "Loading…";
        inline constexpr const char* kThreadFail = "The game thread would not start.";
        inline constexpr const char* kInstalling = "Installing from the disc image…";
        inline constexpr const char* kInstallingFile = "Installing from the disc image…\n%s";
        inline constexpr const char* kInstallingPercent = "Installing from the disc image… %.0f%%\n%s\n\n"
                                                          "Keep the app open until it finishes.";
        inline constexpr const char* kInstallFailed = "The install from the disc image failed:\n";
        inline constexpr const char* kInstallFailedTail = "\n\nThe image was left where it is. Remove it to stop this message.";
        inline constexpr const char* kNeedFiles =
            "PES 2018 needs your game files.\n\n"
            "Copy your Xbox 360 disc (Europe) into the app with the Files app or Apple Devices "
            "(On My iPhone → PES 2018):\n\n"
            "• the disc image (.iso) itself, anywhere in that folder — the game is installed from it "
            "(about 6.5 GB more) and the image is kept, or\n"
            "• the extracted files in the game folder: default.xex, every .cpk file and nxeart.\n\n"
            "The game starts by itself once they are there.";
        inline constexpr const char* kCancel = "Cancel";
        inline constexpr const char* kOK = "OK";
        // touch.mm: the edit banner.
        inline constexpr const char* kEditBanner =
            "EDIT · drag to move · tap one, then SIZE − / + (or pinch) · double tap to hide or show · "
            "STICK = joystick, SKILLS = swipe area";
    }

    inline bool Thai()
    {
        static const bool thai = [] {
            NSString* first = NSLocale.preferredLanguages.firstObject;
            return first != nil && [first hasPrefix:@"th"];
        }();
        return thai;
    }

    inline const std::unordered_map<std::string, const char*>& Table()
    {
        static const std::unordered_map<std::string, const char*> table = {
            // ---- touch.mm: the buttons ------------------------------------------
            { "SWITCH", "TROCAR" },
            // The full pad's shoulders, under LB LT RB RT.
            { "SPRINT", "CORRER" },
            { "SPECIAL", "ESPECIAL" },
            { "MODIFIER", "MODIFICAR." },
            { "MANUAL", "MANUAL" },
            { "CHANGE PLAYER", "TROCAR JOG." },
            { "CANCEL", "CANCELAR" },
            { "TACTICS", "TÁTICA" },
            { "BACK", "VOLTAR" },
            { "START", "INÍCIO" },
            { "PAD", "CONTROLE" },
            { "EDIT", "EDITAR" },
            { "DONE", "CONCLUÍDO" },
            { "GEST", "GESTOS" },
            { "RESET", "RESETAR" },
            { "SIZE −", "TAMANHO -" },
            { "SIZE +", "TAMANHO +" },
            { "STICK", "ANALÓGICO" },
            { "SKILLS", "DRIBLES" },
            { "SET", "BOLA PARADA" },
            { "PLAY", "JOGAR" },
            { "SIDE", "LADO" },
            { "ATTACK", "ATAQUE" },
            { "DEFEND", "DEFESA" },
            { "SKILLS · swipe", "DRIBLES - DESLIZE" },
            { "OFF THE BALL · swipe", "SEM BOLA - DESLIZE" },
            // the set piece extras
            { "TAKER", "GUIA" },
            { "GUIDE", "GUIA" },
            { "FIX", "FIXAR" },
            { "MOD", "AJUSTAR" },
            { "CAM", "CÂMERA" },
            { "CHARGE", "AVANÇAR" },
            { "MIXED", "MISTO" },
            { "MAN", "MARCAR" },
            { "ZONAL", "ZONA" },
            { "STAY DOWN", "NÃO PULAR" },
            { "NEAR POST", "1º PAU" },
            { "JUMP", "PULAR" },
            // ---- touch.mm: PASS, THROUGH, SHOOT and their options ---------------
            { "PASS", "PASSE" },
            { "THROUGH", "LANÇAMENTO" },
            { "SHOOT", "CHUTE" },
            { "SHORT", "CURTO" },
            { "LOFTED / CROSS", "ALTO / CRUZAR" },
            { "LFT PASS / CROSS", "ALTO / CRUZAR" },
            { "LOW CROSS", "CRUZ. BAIXO" },
            { "L CROSS", "CRUZ. BAIXO" },
            { "GROUND CROSS", "CRUZ. RASTEIRO" },
            { "G CROSS", "CRUZ. RASTEIRO" },
            { "ONE-TWO", "TABELA" },
            { "1-2", "TABELA" },
            { "LOFTED THRU", "LANÇ. ALTO" },
            { "LFT THR", "LANÇ. ALTO" },
            { "THRU", "ENFIADA" },
            { "SHOT", "CHUTE" },
            { "LOW SHOT", "CHUTE BAIXO" },
            { "L SHOT", "CHUTE BAIXO" },
            { "PLACED", "COLOCADO" },
            { "FNSSE", "COLOCADO" },
            { "CHIP", "CAVADINHA" },
            { "FAKE", "FINTA CHUTE" },
            { "CROSS / LONG", "CRUZ. / LONGO" },
            { "CROSS", "CRUZAR" },
            { "KNUCKLE / DIP", "FOLHA SECA" },
            { "KNUCKLE", "JUNTA" },
            // what each does without the ball (blue)
            { "PRESS", "PRESSÃO" },
            { "SLIDE", "CARRINHO" },
            { "KEEPER OUT", "SAIR GOLEIRO" },
            { "KEEPER", "GOLEIRO" },
            { "TEAM PRESS", "PRESSÃO TIME" },
            { "TEAM", "PRESSÃO TIME" },
            // ---- the banners and messages ---------------------------------------
            { msg::kEditBanner,
              "EDITAR · Arraste para mover · Toque em um botão para Tamanho -/+ · Toque duplo para ocultar/exibir · "
              "ANALÓGICO = Direcional, DRIBLES = Área de deslize" },
            { msg::kLoading, "Carregando…" },
            { msg::kThreadFail, "Não foi possível iniciar o jogo" },
            { msg::kInstalling, "Instalando da imagem do disco…" },
            { msg::kInstallingFile, "Instalando da imagem do disco…\n%s" },
            { msg::kInstallingPercent,
              "Instalando da imagem do disco… %.0f%%\n%s\n\nMantenha o app aberto até concluir" },
            { msg::kInstallFailed, "Falha ao instalar da imagem do disco:\n" },
            { msg::kInstallFailedTail,
              "\n\nA imagem do disco ainda está na pasta. Exclua-a para não exibir este aviso novamente" },
            { msg::kNeedFiles,
              "PES 2018 precisa dos arquivos do seu jogo\n\n"
              "Copie seu disco Xbox 360 para o app usando o app Arquivos ou Dispositivos Apple "
              "(em No Meu iPhone → PES 2018):\n\n"
              "• A imagem do disco (.iso) em qualquer lugar dessa pasta (será instalada automaticamente) "
              "(usa cerca de 6,5 GB extras), ou\n"
              "• Os arquivos extraídos na pasta Game: default.xex, todos os .cpk e nxeart\n\n"
              "O jogo iniciará automaticamente quando os arquivos estiverem prontos" },
            { msg::kCancel, "CANCELAR" },
            { msg::kOK, "OK" },
        };
        return table;
    }

    // The text to show: Thai when the phone is set to Thai and there is a line
    // for it, else the English as given. UTF-8; the returned pointer lives for
    // the whole run (it is a literal), so it is safe to use as a printf format.
    inline const char* T(const char* english)
    {
        if (!english || !Thai()) return english;
        const auto& table = Table();
        const auto it = table.find(english);
        return it == table.end() ? english : it->second;
    }

    inline NSString* Tr(const char* english)
    {
        const char* text = T(english);
        return [NSString stringWithUTF8String:text ? text : ""] ?: @"";
    }

    // Whether the string has any Thai letters (U+0E00 to U+0E7F).
    inline bool HasThai(NSString* s)
    {
        for (NSUInteger i = 0, n = s.length; i < n; i++)
        {
            const unichar c = [s characterAtIndex:i];
            if (c >= 0x0E00 && c <= 0x0E7F) return true;
        }
        return false;
    }
}
