#pragma once
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <combaseapi.h>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <string>
#include <string_view>

#pragma comment(lib, "ole32.lib")

namespace h2t_saved_games {
namespace fs = std::filesystem;

// FOLDERID_SavedGames = {4C5C32FF-BB9D-43B0-B5B4-2D72E54EAAA4}
inline constexpr GUID kFolderIdSavedGames{
    0x4C5C32FFu, 0xBB9Du, 0x43B0u, {0xB5u, 0xB4u, 0x2Du, 0x72u, 0xE5u, 0x4Eu, 0xAAu, 0xA4u}
};
inline constexpr DWORD kKnownFolderFlagCreate = 0x00008000u;

struct State {
    bool active{};
    bool hooked{};
    const char* status{"unset"};
    std::wstring wide_path{};
    std::string utf8_path{};
    std::atomic<std::uint64_t> hits{0};
    std::atomic<std::uint64_t> passthrough{0};
};

inline std::string wide_to_utf8(std::wstring_view wide) {
    if (wide.empty()) return {};
    const int needed = WideCharToMultiByte(
        CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
    if (needed <= 0) return {};
    std::string out(static_cast<std::size_t>(needed), '\0');
    const int written = WideCharToMultiByte(
        CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), out.data(), needed, nullptr, nullptr);
    return written == needed ? out : std::string{};
}

inline bool configure_from_path(State& state, std::wstring_view raw) noexcept {
    state.active = false;
    state.wide_path.clear();
    state.utf8_path.clear();
    state.hits.store(0, std::memory_order_relaxed);
    state.passthrough.store(0, std::memory_order_relaxed);
    try {
        while (!raw.empty() && (raw.front() == L' ' || raw.front() == L'\t' || raw.front() == L'"'))
            raw.remove_prefix(1);
        while (!raw.empty() && (raw.back() == L' ' || raw.back() == L'\t' || raw.back() == L'"'))
            raw.remove_suffix(1);
        if (raw.empty()) {
            state.status = "unset";
            return false;
        }
        fs::path candidate(raw);
        if (!candidate.is_absolute() || !candidate.has_root_name() || !candidate.has_root_directory()) {
            state.status = "relative_path_refused";
            return false;
        }
        fs::path norm = candidate.lexically_normal();
        std::wstring text = norm.wstring();
        while (text.size() > 3 && (text.back() == L'\\' || text.back() == L'/'))
            text.pop_back();
        std::error_code ec;
        const fs::path app_dir = fs::path(text) / L"Hades II";
        fs::create_directories(app_dir, ec);
        if (ec || !fs::is_directory(text, ec) || !fs::is_directory(app_dir, ec)) {
            state.status = "directory_unavailable";
            return false;
        }
        state.wide_path = std::move(text);
        state.utf8_path = wide_to_utf8(state.wide_path);
        state.active = !state.wide_path.empty() && !state.utf8_path.empty();
        state.status = state.active ? "active" : "encoding_failed";
        return state.active;
    } catch (...) {
        state.status = "exception";
        return false;
    }
}

inline bool configure_from_env(State& state) noexcept {
    wchar_t buffer[32768]{};
    const DWORD len = GetEnvironmentVariableW(L"H2T_SAVED_GAMES_DIR", buffer, static_cast<DWORD>(std::size(buffer)));
    if (len == 0) {
        state.active = false;
        state.status = "unset";
        return false;
    }
    if (len >= std::size(buffer)) {
        state.active = false;
        state.status = "path_too_long";
        return false;
    }
    return configure_from_path(state, std::wstring_view(buffer, len));
}

using KnownFolderFn = HRESULT(WINAPI*)(const GUID&, DWORD, HANDLE, PWSTR*);

inline HRESULT intercept_known_folder(
    State& state,
    const GUID& rfid,
    DWORD dwFlags,
    HANDLE hToken,
    PWSTR* ppszPath,
    KnownFolderFn fallback) noexcept {
    if (state.active && std::memcmp(&rfid, &kFolderIdSavedGames, sizeof(GUID)) == 0) {
        if (!ppszPath) return E_INVALIDARG;
        *ppszPath = nullptr;
        if ((dwFlags & kKnownFolderFlagCreate) != 0)
            CreateDirectoryW(state.wide_path.c_str(), nullptr);
        const std::wstring app_subdir = state.wide_path + L"\\Hades II";
        CreateDirectoryW(app_subdir.c_str(), nullptr);
        const std::size_t bytes = (state.wide_path.size() + 1) * sizeof(wchar_t);
        auto* out = static_cast<wchar_t*>(CoTaskMemAlloc(bytes));
        if (!out) return E_OUTOFMEMORY;
        std::memcpy(out, state.wide_path.c_str(), bytes);
        *ppszPath = out;
        state.hits.fetch_add(1, std::memory_order_relaxed);
        return S_OK;
    }
    state.passthrough.fetch_add(1, std::memory_order_relaxed);
    return fallback ? fallback(rfid, dwFlags, hToken, ppszPath) : E_FAIL;
}

inline State& global() noexcept {
    static State instance;
    return instance;
}
}
