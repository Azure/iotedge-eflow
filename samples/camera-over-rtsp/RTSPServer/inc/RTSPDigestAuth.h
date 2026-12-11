// Copyright (c) Microsoft Corporation. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for more information

#pragma once

#include <algorithm>
#include <map>
#include <string>

namespace RTSPDigestAuth
{
    using Parameters = std::map<std::string, std::string>;

    inline std::string Lower(std::string value)
    {
        for (auto& ch : value)
        {
            if (ch >= 'A' && ch <= 'Z') ch += 'a' - 'A';
        }
        return value;
    }

    inline bool IsToken(char ch)
    {
        return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
            (ch >= '0' && ch <= '9') || std::string("!#$%&'*+-.^_`|~").find(ch) != std::string::npos;
    }

    inline bool ReadHeader(const std::string& message, const std::string& name,
        std::string& scheme, std::string& value)
    {
        // The session can pass subsequent RTSP headers; inspect only this header line.
        auto line = message.substr(0, message.find_first_of("\r\n"));
        if (Lower(line.substr(0, name.size())) != Lower(name)) return false;
        auto pos = line.find_first_not_of(" \t", name.size());
        if (pos == std::string::npos) return false;
        auto end = line.find_first_of(" \t", pos);
        if (end == std::string::npos) return false;
        scheme = Lower(line.substr(pos, end - pos));
        pos = line.find_first_not_of(" \t", end);
        if (pos == std::string::npos) return false;
        end = line.find_last_not_of(" \t");
        value = line.substr(pos, end - pos + 1);
        return true;
    }

    inline bool ParseParameters(const std::string& value, Parameters& params)
    {
        params.clear();
        size_t pos = 0;
        while (pos < value.size())
        {
            while (pos < value.size() && (value[pos] == ' ' || value[pos] == '\t')) ++pos;
            auto start = pos;
            while (pos < value.size() && IsToken(value[pos])) ++pos;
            if (start == pos) return false;
            auto name = Lower(value.substr(start, pos - start));
            while (pos < value.size() && (value[pos] == ' ' || value[pos] == '\t')) ++pos;
            if (pos == value.size() || value[pos++] != '=') return false;
            while (pos < value.size() && (value[pos] == ' ' || value[pos] == '\t')) ++pos;
            if (pos == value.size()) return false;
            std::string parameter;
            if (value[pos] == '"')
            {
                ++pos;
                bool closed = false;
                while (pos < value.size())
                {
                    auto ch = value[pos++];
                    if (ch == '"') { closed = true; break; }
                    if (ch == '\\')
                    {
                        if (pos == value.size()) return false;
                        ch = value[pos++];
                    }
                    if (static_cast<unsigned char>(ch) < 0x20 || ch == 0x7f) return false;
                    parameter += ch;
                }
                if (!closed) return false;
            }
            else
            {
                start = pos;
                while (pos < value.size() && IsToken(value[pos])) ++pos;
                if (start == pos) return false;
                parameter = value.substr(start, pos - start);
            }
            // Ambiguous duplicates must not select a different algorithm or identity.
            if (!params.emplace(name, parameter).second) return false;
            while (pos < value.size() && (value[pos] == ' ' || value[pos] == '\t')) ++pos;
            if (pos == value.size()) return true;
            if (value[pos++] != ',' || pos == value.size()) return false;
        }
        return false;
    }

    inline std::string Challenge(const std::string& nonce)
    {
        return "WWW-Authenticate: Digest realm=\"BeyondTheWall\", nonce=\"" + nonce +
            "\", algorithm=SHA-256, charset=\"UTF-8\", stale=FALSE\r\n";
    }

    inline bool ReadDigest(const std::string& authorization, const std::string& challenge, Parameters& response)
    {
        std::string scheme, value;
        if (!ReadHeader(authorization, "Authorization:", scheme, value) || scheme != "digest" ||
            !ParseParameters(value, response)) return false;
        for (auto required : { "username", "realm", "nonce", "uri", "response", "algorithm" })
        {
            auto it = response.find(required);
            if (it == response.end() || it->second.empty()) return false;
        }
        if (Lower(response.at("algorithm")) != "sha-256") return false;
        // This sample advertises the original no-qop digest exchange, not auth/auth-int or -sess.
        if (response.count("qop") || response.count("nc") || response.count("cnonce")) return false;
        const auto& digest = response.at("response");
        if (digest.size() != 64 || !std::all_of(digest.begin(), digest.end(), [](char ch)
            { return (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F'); })) return false;

        size_t pos = 0;
        while (pos < challenge.size())
        {
            auto end = challenge.find('\n', pos);
            if (ReadHeader(challenge.substr(pos, end - pos), "WWW-Authenticate:", scheme, value) && scheme == "digest")
            {
                Parameters sent;
                return ParseParameters(value, sent) && sent.count("algorithm") &&
                    Lower(sent.at("algorithm")) == "sha-256" && sent.count("realm") && sent.count("nonce") &&
                    response.at("realm") == sent.at("realm") && response.at("nonce") == sent.at("nonce");
            }
            if (end == std::string::npos) break;
            pos = end + 1;
        }
        return false;
    }

    template<typename Sha256>
    bool VerifyDigest(const Parameters& response, const std::string& password,
        const std::string& method, Sha256 sha256)
    {
        auto ha1 = sha256(response.at("username") + ":" + response.at("realm") + ":" + password);
        auto ha2 = sha256(method + ":" + response.at("uri"));
        auto expected = sha256(ha1 + ":" + response.at("nonce") + ":" + ha2);
        auto received = Lower(response.at("response"));
        if (expected.size() != received.size()) return false;
        unsigned char difference = 0;
        for (size_t i = 0; i < expected.size(); ++i) difference |= expected[i] ^ received[i];
        return difference == 0;
    }
}
