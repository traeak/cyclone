// Golden data and the oracle for cyclone's alternate encoder
// (src/format/marshal.zig). Built by build.sh.
//
//   marshalq golden < CASES    parses each case's request and response with
//                              ATS's own parser, marshals them with
//                              HTTPInfo::marshal, unmarshals them, and prints
//                              the case as cyclone's encoder input (the
//                              strings ATS stored) followed by a dump of
//                              everything ATS holds after unmarshalling.
//                              Output is src/testdata/marshal_golden.txt.
//   marshalq dump < HEX        unmarshals marshalled alternates (cyclone's,
//                              or ones read from a cache) and prints the same
//                              dump, to compare with the golden one.
//
// CASES, from gen-marshal-cases.py (strings are quoted, with C escapes):
//   case NAME
//   meta ID RID KEY_HEX OBJECT_SIZE SENT RECEIVED [FRAG_OFFSET...]
//   targeted "NAME"...     optional: proxy.config.http.cache.targeted_cache_control_headers
//   req "RAW REQUEST"
//   resp "RAW RESPONSE"
//   end
//
// HEX: `case NAME` then `hex HEXBYTES` (one alternate). Each is read as if
// marked MARSHALED, so ATS rebuilds its well-known-string indexes, presence
// bits and slot accelerators from the strings, as a build with another
// string table would; otherwise an alternate ATS wrote would show the ones
// it kept, which can carry the history of deleted fields.
//
// Golden output per case (strings as in the dump: - is a null pointer):
//   case NAME
//   alt ID RID KEY_HEX OBJECT_SIZE SENT RECEIVED [FRAG_OFFSET...]
//   targeted "NAME"...
//   req "METHOD" MAJOR MINOR
//   url "SCHEME" "USER" "PASSWORD" "HOST" "PORT" "PATH" "PARAMS" "QUERY" "FRAGMENT" PATH_IS_EMPTY
//   f "NAME" "VALUE"           the request's fields in slot order
//   resp STATUS "REASON" MAJOR MINOR
//   f "NAME" "VALUE"
//   = ...                      the dump
//   end
// or, when ATS's parser rejects the request or response:
//   case NAME
//   skip request|response does not parse
//   end
//
// Dump lines (a null string pointer prints as -):
//   = alt ID RID KEY SIZE SENT RECEIVED FRAGS...
//   = req|resp polarity P version MAJOR.MINOR
//   = method STR | = status N STR
//   = url SCHEME USER PASSWORD HOST PORT PATH PARAMS QUERY FRAGMENT port N type T typecode C clean C empty E
//   = cooked MASK MAX_AGE S_MAXAGE MAX_STALE MIN_FRESH PRAGMA_NO_CACHE
//   = block B freetop N [tail]
//   = field B.S NAME VALUE flags F next B.S|-      (live slots)
//   = slot B.S readiness R                         (others)
//   = wks method M scheme S fields I... presence BITS accel A B C D
//   = print STR                HTTPHdr::print
//   = copy same|differs        HTTPHdr::copy, then print
// Before printing, each field's n_v_raw_printable is cleared, so fields
// print as "Name: value". The parser sets it to have a field reprinted with
// its original spacing; cyclone does not keep that spacing.
#include "proxy/hdrs/HTTP.h"
#include "proxy/hdrs/MIME.h"
#include "proxy/hdrs/URL.h"
#include "tscore/CryptoHash.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <sstream>
#include <string>
#include <string_view>
#include <vector>

extern int cmd_disable_pfreelist;

namespace
{
std::string
quote(std::string_view s)
{
  std::string out = "\"";
  char        hex[8];
  for (unsigned char c : s) {
    if (c == '"' || c == '\\') {
      out += '\\';
      out += c;
    } else if (c < 0x20 || c >= 0x7f) {
      snprintf(hex, sizeof(hex), "\\x%02x", c);
      out += hex;
    } else {
      out += c;
    }
  }
  return out + "\"";
}

std::string
nstr(const char *p, int len)
{
  return p ? quote(std::string_view(p, len)) : std::string("-");
}

// Reads a quoted string with C escapes from `in` at `pos`.
std::string
unquote(std::string_view in, size_t &pos)
{
  while (pos < in.size() && in[pos] == ' ') {
    ++pos;
  }
  if (pos >= in.size() || in[pos] != '"') {
    fprintf(stderr, "expected a quoted string: %.*s\n", int(in.size()), in.data());
    exit(1);
  }
  std::string out;
  for (++pos; pos < in.size() && in[pos] != '"'; ++pos) {
    char c = in[pos];
    if (c != '\\') {
      out += c;
      continue;
    }
    c = in[++pos];
    switch (c) {
    case 'r':
      out += '\r';
      break;
    case 'n':
      out += '\n';
      break;
    case 't':
      out += '\t';
      break;
    case 'x':
      out += char(strtol(std::string(in.substr(pos + 1, 2)).c_str(), nullptr, 16));
      pos += 2;
      break;
    default:
      out += c;
    }
  }
  ++pos;
  return out;
}

std::string
printed(const HTTPHdr *h)
{
  std::string out;
  char        buf[4096];
  int         offset = 0;
  for (;;) {
    int used = 0, skip = offset;
    int done = h->print(buf, sizeof(buf), &used, &skip);
    out.append(buf, used);
    offset += used;
    if (done) {
      break;
    }
  }
  return out;
}

// Slot of `f` in the header's blocks, as B.S.
std::string
slot_of(MIMEHdrImpl *m, const MIMEField *f)
{
  int b = 0;
  for (MIMEFieldBlockImpl *blk = &m->m_first_fblock; blk; blk = blk->m_next, ++b) {
    if (f >= blk->m_field_slots && f < blk->m_field_slots + MIME_FIELD_BLOCK_SLOTS) {
      return std::to_string(b) + "." + std::to_string(f - blk->m_field_slots);
    }
  }
  return "?";
}

void
dump_hdr(HTTPHdr *h, const char *tag)
{
  HTTPHdrImpl *hi = h->m_http;
  printf("= %s polarity %d version %d.%d\n", tag, int(hi->m_polarity), hi->m_version.get_major(), hi->m_version.get_minor());
  std::string wks_url = "-";
  if (hi->m_polarity == HTTPType::REQUEST) {
    printf("= method %s\n", nstr(hi->u.req.m_ptr_method, hi->u.req.m_len_method).c_str());
    URLImpl *u = hi->u.req.m_url_impl;
    if (u) {
      printf("= url %s %s %s %s %s %s %s %s %s port %u type %u typecode %u clean %u empty %u\n",
             nstr(u->m_ptr_scheme, u->m_len_scheme).c_str(), nstr(u->m_ptr_user, u->m_len_user).c_str(),
             nstr(u->m_ptr_password, u->m_len_password).c_str(), nstr(u->m_ptr_host, u->m_len_host).c_str(),
             nstr(u->m_ptr_port, u->m_len_port).c_str(), nstr(u->m_ptr_path, u->m_len_path).c_str(),
             nstr(u->m_ptr_params, u->m_len_params).c_str(), nstr(u->m_ptr_query, u->m_len_query).c_str(),
             nstr(u->m_ptr_fragment, u->m_len_fragment).c_str(), unsigned(u->m_port), unsigned(u->m_url_type),
             unsigned(u->m_type_code), unsigned(u->m_clean), unsigned(u->m_path_is_empty));
      wks_url = std::to_string(u->m_scheme_wks_idx);
    }
  } else {
    printf("= status %d %s\n", int(hi->u.resp.m_status), nstr(hi->u.resp.m_ptr_reason, hi->u.resp.m_len_reason).c_str());
  }

  MIMEHdrImpl *m = hi->m_fields_impl;
  auto        &cc = m->m_cooked_stuff.m_cache_control;
  printf("= cooked %#x %d %d %d %d %d\n", cc.m_mask, cc.m_secs_max_age, cc.m_secs_s_maxage, cc.m_secs_max_stale,
         cc.m_secs_min_fresh, int(m->m_cooked_stuff.m_pragma.m_no_cache));
  std::string wks_fields;
  int         b = 0;
  for (MIMEFieldBlockImpl *blk = &m->m_first_fblock; blk; blk = blk->m_next, ++b) {
    printf("= block %d freetop %u%s\n", b, blk->m_freetop, blk == m->m_fblock_list_tail ? " tail" : "");
    for (unsigned s = 0; s < blk->m_freetop; ++s) {
      MIMEField *f = &blk->m_field_slots[s];
      if (f->is_live()) {
        printf("= field %d.%u %s %s flags %u next %s\n", b, s, nstr(f->m_ptr_name, f->m_len_name).c_str(),
               nstr(f->m_ptr_value, f->m_len_value).c_str(), unsigned(f->m_flags),
               f->m_next_dup ? slot_of(m, f->m_next_dup).c_str() : "-");
        wks_fields += " " + std::to_string(f->m_wks_idx);
      } else {
        printf("= slot %d.%u readiness %u\n", b, s, unsigned(f->m_readiness));
      }
    }
  }
  int method_wks = hi->m_polarity == HTTPType::REQUEST ? hi->u.req.m_method_wks_idx : -1;
  printf("= wks method %d scheme %s fields%s presence %#llx accel %#x %#x %#x %#x\n", method_wks, wks_url.c_str(),
         wks_fields.c_str(), (unsigned long long)m->m_presence_bits, m->m_slot_accelerators[0], m->m_slot_accelerators[1],
         m->m_slot_accelerators[2], m->m_slot_accelerators[3]);

  for (MIMEFieldBlockImpl *blk = &m->m_first_fblock; blk; blk = blk->m_next) {
    for (unsigned s = 0; s < blk->m_freetop; ++s) {
      blk->m_field_slots[s].m_n_v_raw_printable = 0;
    }
  }
  std::string text = printed(h);
  printf("= print %s\n", quote(text).c_str());
  HTTPHdr copy;
  copy.create(hi->m_polarity);
  copy.copy(h);
  printf("= copy %s\n", printed(&copy) == text ? "same" : "differs");
  copy.destroy();
}

void
dump(HTTPCacheAlt *alt)
{
  HTTPInfo info;
  info.m_alt = alt;
  char hex[CRYPTO_HEX_SIZE];
  printf("= alt %d %d %s %lld %lld %lld", alt->m_id, alt->m_rid, info.object_key_get().toHexStr(hex),
         (long long)info.object_size_get(), (long long)info.request_sent_time_get(), (long long)info.response_received_time_get());
  for (int j = 0; j < info.get_frag_offset_count(); ++j) {
    printf(" %llu", (unsigned long long)info.get_frag_table()[j]);
  }
  putchar('\n');
  if (alt->m_request_hdr.valid()) {
    dump_hdr(&alt->m_request_hdr, "req");
  }
  if (alt->m_response_hdr.valid()) {
    dump_hdr(&alt->m_response_hdr, "resp");
  }
}

// The stored strings of a header, as the encoder's input.
void
spec(HTTPHdr *h)
{
  HTTPHdrImpl *hi = h->m_http;
  auto         s  = nstr;
  if (hi->m_polarity == HTTPType::REQUEST) {
    printf("req %s %d %d\n", s(hi->u.req.m_ptr_method, hi->u.req.m_len_method).c_str(), hi->m_version.get_major(),
           hi->m_version.get_minor());
    if (URLImpl *u = hi->u.req.m_url_impl) {
      printf("url %s %s %s %s %s %s %s %s %s %u\n", s(u->m_ptr_scheme, u->m_len_scheme).c_str(), s(u->m_ptr_user, u->m_len_user).c_str(),
             s(u->m_ptr_password, u->m_len_password).c_str(), s(u->m_ptr_host, u->m_len_host).c_str(),
             s(u->m_ptr_port, u->m_len_port).c_str(), s(u->m_ptr_path, u->m_len_path).c_str(),
             s(u->m_ptr_params, u->m_len_params).c_str(), s(u->m_ptr_query, u->m_len_query).c_str(),
             s(u->m_ptr_fragment, u->m_len_fragment).c_str(), unsigned(u->m_path_is_empty));
    }
  } else {
    printf("resp %d %s %d %d\n", int(hi->u.resp.m_status), s(hi->u.resp.m_ptr_reason, hi->u.resp.m_len_reason).c_str(),
           hi->m_version.get_major(), hi->m_version.get_minor());
  }
  // The stored bytes: name_get() would give a well-known name's canonical
  // spelling instead.
  for (MIMEFieldBlockImpl *blk = &hi->m_fields_impl->m_first_fblock; blk; blk = blk->m_next) {
    for (unsigned i = 0; i < blk->m_freetop; ++i) {
      MIMEField *f = &blk->m_field_slots[i];
      if (f->is_live()) {
        printf("f %s %s\n", nstr(f->m_ptr_name, f->m_len_name).c_str(), nstr(f->m_ptr_value, f->m_len_value).c_str());
      }
    }
  }
}

int
golden()
{
  std::string              line, meta, req_text, resp_text;
  std::vector<std::string> targeted;
  while (std::getline(std::cin, line)) {
    std::string_view l = line;
    size_t           pos;
    if (l.starts_with("case ")) {
      puts(line.c_str());
      targeted.clear();
    } else if (l.starts_with("meta ")) {
      meta = line.substr(5);
    } else if (l.starts_with("targeted")) {
      for (pos = 8; pos < l.size();) {
        targeted.push_back(unquote(l, pos));
      }
    } else if (l.starts_with("req ")) {
      pos      = 4;
      req_text = unquote(l, pos);
    } else if (l.starts_with("resp ")) {
      pos       = 5;
      resp_text = unquote(l, pos);
    } else if (l == "end") {
      std::istringstream ms(meta);
      int                id, rid;
      std::string        key;
      long long          size, sent, recv;
      ms >> id >> rid >> key >> size >> sent >> recv;

      HTTPParser  parser;
      HTTPHdr     req, resp;
      const char *start = req_text.data();
      http_parser_init(&parser);
      req.create(HTTPType::REQUEST);
      resp.create(HTTPType::RESPONSE);
      bool req_ok = req.parse_req(&parser, &start, req_text.data() + req_text.size(), true) == ParseResult::DONE;
      http_parser_clear(&parser);
      http_parser_init(&parser);
      start        = resp_text.data();
      bool resp_ok = resp.parse_resp(&parser, &start, resp_text.data() + resp_text.size(), true) == ParseResult::DONE;
      http_parser_clear(&parser);
      if (!req_ok || !resp_ok) {
        // ATS would not have cached it; say so and go on.
        printf("skip %s does not parse\nend\n", req_ok ? "response" : "request");
        req.destroy();
        resp.destroy();
        continue;
      }
      // As HttpSM does with the server response.
      std::vector<std::string_view> views(targeted.begin(), targeted.end());
      if (!views.empty()) {
        resp.m_mime->recompute_cooked_stuff(nullptr, views.data(), views.size());
      }

      HTTPInfo info;
      info.create();
      info.m_alt->m_id  = id;
      info.m_alt->m_rid = rid;
      CryptoHash hash;
      for (int i = 0; i < 16; ++i) {
        reinterpret_cast<uint8_t *>(&hash)[i] = uint8_t(strtol(key.substr(i * 2, 2).c_str(), nullptr, 16));
      }
      info.object_key_set(hash);
      info.object_size_set(size);
      info.request_sent_time_set(sent);
      info.response_received_time_set(recv);
      unsigned long long off;
      while (ms >> off) {
        info.push_frag_offset(off);
      }
      info.request_set(&req);
      info.response_set(&resp);

      int                   len = info.marshal_length();
      std::vector<uint64_t> store(len / 8 + 1);
      char                 *buf  = reinterpret_cast<char *>(store.data());
      int                   used = info.marshal(buf, len);
      if (HTTPInfo::unmarshal(buf, used, nullptr) != used) {
        fprintf(stderr, "unmarshal failed\n");
        return 1;
      }
      HTTPCacheAlt *alt = reinterpret_cast<HTTPCacheAlt *>(buf);

      printf("alt %s\n", meta.c_str());
      if (!targeted.empty()) {
        printf("targeted");
        for (auto &t : targeted) {
          printf(" %s", quote(t).c_str());
        }
        putchar('\n');
      }
      spec(&alt->m_request_hdr);
      spec(&alt->m_response_hdr);
      dump(alt);
      puts("end");
      info.destroy();
      req.destroy();
      resp.destroy();
    }
  }
  return 0;
}

int
dump_hex()
{
  std::string line;
  while (std::getline(std::cin, line)) {
    if (line.starts_with("case ")) {
      puts(line.c_str());
    } else if (line.starts_with("hex ")) {
      std::string_view      hex = std::string_view(line).substr(4);
      size_t                len = hex.size() / 2;
      std::vector<uint64_t> store(len / 8 + 1);
      char                 *buf = reinterpret_cast<char *>(store.data());
      for (size_t i = 0; i < len; ++i) {
        buf[i] = char(strtol(std::string(hex.substr(i * 2, 2)).c_str(), nullptr, 16));
      }
      auto *alt = reinterpret_cast<HTTPCacheAlt *>(buf);
      if (alt->m_magic == CacheAltMagic::MARSHALED_WKS) {
        alt->m_magic = CacheAltMagic::MARSHALED;
        len         -= sizeof(uint64_t); // the identity at the end
      }
      int r = HTTPInfo::unmarshal(buf, int(len), nullptr);
      if (r != int(len)) {
        printf("= unmarshal returned %d of %zu\nend\n", r, len);
        continue;
      }
      dump(reinterpret_cast<HTTPCacheAlt *>(buf));
      puts("end");
    }
  }
  return 0;
}
} // namespace

int
main(int argc, char **argv)
{
  cmd_disable_pfreelist = true;
  http_init();
  std::string_view mode = argc > 1 ? argv[1] : "";
  if (mode == "golden") {
    return golden();
  } else if (mode == "dump") {
    return dump_hex();
  }
  fprintf(stderr, "usage: marshalq golden|dump\n");
  return 2;
}
