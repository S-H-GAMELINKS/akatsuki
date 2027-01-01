// Akatsuki C++ extension test. AkatsukiCxxTest.run returns a Hash with the result of each checked item
#include <ruby.h>

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <map>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace {

// Initialisation of global objects (.init_array)
struct StaticInit {
    int value;
    StaticInit() : value(42) {}
};
StaticInit static_init;

struct CustomError : std::runtime_error {
    explicit CustomError(const std::string &m) : std::runtime_error(m) {}
};

[[noreturn]] void deep_throw(int depth) {
    if (depth == 0) throw CustomError("deep");
    std::string guard = "frame" + std::to_string(depth); // destructor runs during unwinding
    deep_throw(depth - 1);
}

std::string exceptions() {
    std::ostringstream out;
    try { deep_throw(5); } catch (const CustomError &e) { out << "custom:" << e.what(); }
    try {
        try { throw std::out_of_range("inner"); } catch (...) { throw; }
    } catch (const std::logic_error &e) { out << ",rethrow:" << e.what(); }
    try { std::vector<int>().at(1); } catch (const std::out_of_range &) { out << ",at"; }
    try { throw 7; } catch (...) { out << ",any"; }
    return out.str();
}

thread_local int tls_counter = 0;

std::string threads() {
    std::mutex m;
    std::condition_variable cv;
    int ready = 0;
    std::atomic<int> sum{0};
    std::vector<std::thread> workers;
    for (int i = 1; i <= 4; i++) {
        workers.emplace_back([&, i] {
            for (int j = 0; j < 1000; j++) tls_counter++;
            sum += tls_counter * i;
            std::lock_guard<std::mutex> lock(m);
            ready++;
            cv.notify_one();
        });
    }
    {
        std::unique_lock<std::mutex> lock(m);
        cv.wait(lock, [&] { return ready == 4; });
    }
    for (auto &t : workers) t.join();
    // std::atomic wait and notify (futex)
    std::atomic<int> flag{0};
    std::thread waker([&] { flag.store(1); flag.notify_one(); });
    flag.wait(0);
    waker.join();
    return "sum:" + std::to_string(sum.load()) + ",tls:" + std::to_string(tls_counter) + ",flag:" +
           std::to_string(flag.load());
}

std::string containers() {
    std::map<std::string, int> m{{"b", 2}, {"a", 1}, {"c", 3}};
    std::vector<int> v{5, 3, 9, 1};
    std::sort(v.begin(), v.end());
    std::ostringstream out;
    for (auto &kv : m) out << kv.first << kv.second;
    out << ":";
    for (int x : v) out << x;
    return out.str();
}

VALUE run(VALUE) {
    VALUE h = rb_hash_new();
    rb_hash_aset(h, rb_str_new_cstr("static_init"), INT2NUM(static_init.value));
    rb_hash_aset(h, rb_str_new_cstr("exceptions"), rb_str_new_cstr(exceptions().c_str()));
    rb_hash_aset(h, rb_str_new_cstr("threads"), rb_str_new_cstr(threads().c_str()));
    rb_hash_aset(h, rb_str_new_cstr("containers"), rb_str_new_cstr(containers().c_str()));
    return h;
}

// Convert C++ exceptions into Ruby exceptions (C++ exceptions must not cross Ruby frames)
VALUE raise_cxx(VALUE, VALUE msg) {
    std::string error;
    try {
        throw std::runtime_error(StringValueCStr(msg));
    } catch (const std::exception &e) {
        error = e.what();
    }
    rb_raise(rb_eRuntimeError, "C++: %s", error.c_str());
    return Qnil;
}

} // namespace

extern "C" void Init_akatsuki_cxx_test() {
    VALUE mod = rb_define_module("AkatsukiCxxTest");
    rb_define_module_function(mod, "run", RUBY_METHOD_FUNC(run), 0);
    rb_define_module_function(mod, "raise_cxx", RUBY_METHOD_FUNC(raise_cxx), 1);
}
