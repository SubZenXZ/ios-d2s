#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

static int is_printable_str(const char *buf, size_t len) {
	if (len == 0) return 0;
	size_t n = (buf[len - 1] == '\0') ? len - 1 : len;
	if (n == 0) return 0;
	for (size_t i = 0; i < n; i++) {
		unsigned char c = (unsigned char)buf[i];
		if (c == '\n' || c == '\r' || c == '\t') continue;
		if (c < 0x20 || c > 0x7e) return 0;
	}
	return 1;
}

static int read_sysctl(const char *name) {
	size_t sz = 0;
	if (sysctlbyname(name, NULL, &sz, NULL, 0) != 0) {
		fprintf(stderr, "sysctlbyname(%s): %s\n", name, strerror(errno));
		return 1;
	}
	if (sz == 0) {
		printf("%s: (empty)\n", name);
		return 0;
	}
	size_t cap = sz + 256;
	char *buf = malloc(cap + 1);
	if (!buf) return 1;
	memset(buf, 0, cap + 1);
	if (sysctlbyname(name, buf, &cap, NULL, 0) != 0) {
		fprintf(stderr, "sysctlbyname(%s): %s\n", name, strerror(errno));
		free(buf);
		return 1;
	}
	sz = cap;
	if (sz == sizeof(int32_t) && !is_printable_str(buf, sz)) {
		int32_t v = 0;
		memcpy(&v, buf, sizeof(v));
		printf("%s: %d\n", name, v);
	} else if (sz == sizeof(int64_t) && !is_printable_str(buf, sz)) {
		int64_t v = 0;
		memcpy(&v, buf, sizeof(v));
		printf("%s: %lld\n", name, (long long)v);
	} else {
		printf("%s: %.*s\n", name, (int)sz, buf);
	}
	free(buf);
	return 0;
}

static int write_sysctl(const char *arg, int force_str) {
	const char *eq = strchr(arg, '=');
	if (!eq || eq == arg) {
		fprintf(stderr, "usage: d2s-sysctl [-w|-s] name=val\n");
		return 1;
	}
	char name[256];
	size_t nlen = (size_t)(eq - arg);
	if (nlen >= sizeof(name)) return 1;
	memcpy(name, arg, nlen);
	name[nlen] = '\0';

	const char *rhs = eq + 1;
	char *end = NULL;
	long v = strtol(rhs, &end, 0);
	if (!force_str && rhs[0] != '\0' && end != rhs && *end == '\0') {
		int32_t val = (int32_t)v;
		if (sysctlbyname(name, NULL, NULL, &val, sizeof(val)) == 0) {
			printf("%s -> %d\n", name, val);
			return 0;
		}
		if (errno != EINVAL) {
			fprintf(stderr, "sysctlbyname(-w %s=%d): %s\n", name, val, strerror(errno));
			return 1;
		}
	}

	if (sysctlbyname(name, NULL, NULL, (void *)rhs, strlen(rhs) + 1) != 0) {
		fprintf(stderr, "sysctlbyname(%s %s=%s): %s\n",
		    force_str ? "-s" : "-w", name, rhs, strerror(errno));
		return 1;
	}
	printf("%s -> %s\n", name, rhs);
	return 0;
}

int main(int argc, char **argv) {
	if (argc < 2) {
		fprintf(stderr, "usage: %s [-w name=val | -s name=str | name ...]\n", argv[0]);
		return 1;
	}
	if (strcmp(argv[1], "-w") == 0 || strcmp(argv[1], "-s") == 0) {
		int force_str = (strcmp(argv[1], "-s") == 0);
		int rc = 0;
		for (int i = 2; i < argc; i++) rc |= write_sysctl(argv[i], force_str);
		return rc;
	}
	int rc = 0;
	for (int i = 1; i < argc; i++) rc |= read_sysctl(argv[i]);
	return rc;
}
