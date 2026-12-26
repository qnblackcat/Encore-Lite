// std::pmr's classes and functions, which libc++ has since iOS 17. The headers have the rest of them inline.
#include <atomic>
#include <memory_resource>
#include <new>
namespace std { inline namespace __1 { namespace pmr {
memory_resource::~memory_resource() = default;
namespace {
struct NewDelete final : memory_resource {
    void *do_allocate(size_t n, size_t a) override { return a > __STDCPP_DEFAULT_NEW_ALIGNMENT__ ? ::operator new(n, align_val_t(a)) : ::operator new(n); }
    void do_deallocate(void *p, size_t, size_t a) override { if (a > __STDCPP_DEFAULT_NEW_ALIGNMENT__) ::operator delete(p, align_val_t(a)); else ::operator delete(p); }
    bool do_is_equal(const memory_resource &o) const noexcept override { return this == &o; }
};
struct Null final : memory_resource {
    void *do_allocate(size_t, size_t) override { throw bad_alloc(); }
    void do_deallocate(void *, size_t, size_t) override {}
    bool do_is_equal(const memory_resource &o) const noexcept override { return this == &o; }
};
atomic<memory_resource *> &current() { static atomic<memory_resource *> r{new_delete_resource()}; return r; }
}
memory_resource *new_delete_resource() noexcept { static auto *r = new NewDelete; return r; }     // never destroyed
memory_resource *null_memory_resource() noexcept { static auto *r = new Null; return r; }
memory_resource *get_default_resource() noexcept { return current().load(); }
memory_resource *set_default_resource(memory_resource *r) noexcept { return current().exchange(r ? r : new_delete_resource()); }

// Takes from the end of the buffer down, as the header's constructor and release() expect.
static void *take(char *start, char *&end, size_t bytes, size_t align) {
    if (!end || (size_t)(end - start) < bytes) return nullptr;
    char *p = (char *)((uintptr_t)(end - bytes) & ~(uintptr_t)(align - 1));
    if (p < start) return nullptr;
    return end = p;
}
void *monotonic_buffer_resource::do_allocate(size_t bytes, size_t align) {
    if (void *p = take(__initial_.__start_, __initial_.__cur_, bytes, align)) return p;
    if (__chunks_) if (void *p = take(__chunks_->__start_, __chunks_->__cur_, bytes, align)) return p;
    const size_t footerAlign = alignof(__chunk_footer), a = align > footerAlign ? align : footerAlign;
    size_t last = __chunks_ ? __chunks_->__allocation_size() : __initial_.__start_ ? (size_t)(__initial_.__end_ - __initial_.__start_) : __initial_.__size_;
    size_t want = bytes + sizeof(__chunk_footer), size = last < 1024 ? 1024 : last;
    if (want < bytes || want > SIZE_MAX / 4) throw bad_alloc();
    while (size < want) size *= 2;
    if (__chunks_ && size <= SIZE_MAX / 4) size *= 2;
    size = (size + a - 1) & ~(a - 1);
    char *start = (char *)__res_->allocate(size, a);
    auto *footer = (__chunk_footer *)(start + size - sizeof(__chunk_footer));
    footer->__next_ = __chunks_; footer->__start_ = start; footer->__cur_ = (char *)footer; footer->__align_ = a;
    __chunks_ = footer;
    return take(start, footer->__cur_, bytes, align);
}
}}}
