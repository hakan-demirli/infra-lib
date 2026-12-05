#include "vmlinux.h"
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>

char _license[] SEC("license") = "GPL";

#define PATH_MAX 4096
#define MAX_PROGRAM_HEADERS 64
#define EI_CLASS 4
#define ELFCLASS64 2
#define PT_INTERP 3
#define S_ISUID 04000
#define S_ISGID 02000
#define ENOENT 2
#define ENOEXEC 8
#define ENAMETOOLONG 36

#define ORIGIN "$ORIGIN"
#define ORIGIN_LENGTH (sizeof(ORIGIN) - 1)
#define ORIGIN_PREFIX ORIGIN "/"
#define ORIGIN_PREFIX_LENGTH (ORIGIN_LENGTH + 1)

extern int bpf_dynptr_from_file(struct file *file, __u32 flags,
				struct bpf_dynptr *ptr__uninit) __ksym;
extern int bpf_dynptr_file_discard(struct bpf_dynptr *dynptr) __ksym;
extern int bpf_path_d_path(const struct path *path, char *buf,
			   size_t buf__sz) __ksym;
extern int bpf_binprm_set_interp(struct linux_binprm *bprm, const char *path,
				 size_t path__sz) __ksym;
extern int bpf_binprm_set_flags(struct linux_binprm *bprm,
				enum bpf_binprm_flags flags) __ksym;

struct resolution {
	char interpreter[PATH_MAX];
	char path[PATH_MAX];
};

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 512);
	__type(key, __u64);
	__type(value, struct resolution);
} resolutions SEC(".maps");

static const struct resolution empty_resolution;

static bool is_elf64(struct linux_binprm *bprm)
{
	return bprm->buf[0] == 0x7f && bprm->buf[1] == 'E' &&
	       bprm->buf[2] == 'L' && bprm->buf[3] == 'F' &&
	       bprm->buf[EI_CLASS] == ELFCLASS64;
}

static bool raises_privileges(struct linux_binprm *bprm)
{
	return bprm->file->f_inode->i_mode & (S_ISUID | S_ISGID);
}

static bool read_interpreter_header(struct bpf_dynptr *file,
				    struct elf64_phdr *header)
{
	struct elf64_hdr elf;
	int i;

	if (bpf_dynptr_read(&elf, sizeof(elf), file, 0, 0))
		return false;
	if (elf.e_phentsize != sizeof(struct elf64_phdr))
		return false;

	bpf_for(i, 0, elf.e_phnum) {
		if (i >= MAX_PROGRAM_HEADERS)
			return false;
		if (bpf_dynptr_read(header, sizeof(*header), file,
				    elf.e_phoff + i * sizeof(*header), 0))
			return false;
		if (header->p_type == PT_INTERP)
			return true;
	}
	return false;
}

SEC("struct_ops.s/match")
bool BPF_PROG(origin_loader_match, struct linux_binprm *bprm)
{
	char prefix[ORIGIN_PREFIX_LENGTH] = {};
	struct elf64_phdr header;
	struct bpf_dynptr file;
	bool relative = false;

	if (!is_elf64(bprm) || raises_privileges(bprm))
		return false;

	if (!bpf_dynptr_from_file(bprm->file, 0, &file) &&
	    read_interpreter_header(&file, &header) &&
	    header.p_filesz > ORIGIN_PREFIX_LENGTH &&
	    !bpf_dynptr_read(prefix, sizeof(prefix), &file, header.p_offset, 0))
		relative = !bpf_strncmp(prefix, sizeof(prefix), ORIGIN_PREFIX);

	bpf_dynptr_file_discard(&file);
	return relative;
}

SEC("struct_ops.s/load")
int BPF_PROG(origin_loader_load, struct linux_binprm *bprm)
{
	__u32 interpreter_size, terminator, suffix_size, resolved_size, directory_end;
	struct resolution *resolution;
	struct elf64_phdr header;
	struct bpf_dynptr file;
	int result = -ENOEXEC;
	int length, i;
	__u64 id;

	if (bpf_dynptr_from_file(bprm->file, 0, &file) ||
	    !read_interpreter_header(&file, &header))
		goto discard;

	interpreter_size = header.p_filesz;
	if (interpreter_size <= ORIGIN_PREFIX_LENGTH ||
	    interpreter_size >= PATH_MAX)
		goto discard;
	interpreter_size &= PATH_MAX - 1;
	barrier_var(interpreter_size);
	terminator = (interpreter_size - 1) & (PATH_MAX - 1);

	id = bpf_get_current_pid_tgid();
	if (bpf_map_update_elem(&resolutions, &id, &empty_resolution, BPF_ANY))
		goto discard;
	resolution = bpf_map_lookup_elem(&resolutions, &id);
	if (!resolution)
		goto release;

	if (bpf_dynptr_read(resolution->interpreter, interpreter_size, &file,
			    header.p_offset, 0) ||
	    resolution->interpreter[terminator] != '\0' ||
	    bpf_strncmp(resolution->interpreter, ORIGIN_PREFIX_LENGTH,
			ORIGIN_PREFIX))
		goto release;

	result = -ENOENT;
	length = bpf_path_d_path(&bprm->file->f_path, resolution->path,
				 sizeof(resolution->path));
	if (length <= 0 || length > sizeof(resolution->path) ||
	    resolution->path[0] != '/')
		goto release;

	directory_end = 0;
	bpf_for(i, 1, length - 1) {
		if (i >= PATH_MAX)
			break;
		if (resolution->path[i] == '/')
			directory_end = i;
	}

	suffix_size = interpreter_size - ORIGIN_LENGTH;
	resolved_size = directory_end + suffix_size;
	if (resolved_size > PATH_MAX) {
		result = -ENAMETOOLONG;
		goto release;
	}
	bpf_for(i, 0, suffix_size) {
		__u32 from = ORIGIN_LENGTH + i, to = directory_end + i;

		if (from >= PATH_MAX || to >= PATH_MAX)
			break;
		resolution->path[to] = resolution->interpreter[from];
	}

	result = bpf_binprm_set_flags(bprm, BPF_BINPRM_LOADER);
	if (!result)
		result = bpf_binprm_set_interp(bprm, resolution->path,
					       resolved_size);
release:
	bpf_map_delete_elem(&resolutions, &id);
discard:
	bpf_dynptr_file_discard(&file);
	return result;
}

SEC(".struct_ops.link")
struct binfmt_misc_ops origin_loader = {
	.match = (void *)origin_loader_match,
	.load = (void *)origin_loader_load,
	.name = "origin_loader",
};
