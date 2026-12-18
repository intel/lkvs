// SPDX-License-Identifier: GPL-2.0-or-later

/*
 * Author: Ammy Yi (ammy.yi@intel.com)
 */

/*
 * This test will check if telemetry is working.
 */

#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <stdio.h>
#include <fcntl.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>

enum read_status {
	READ_ERROR = -1,
	READ_COMPLETE,
	READ_EOF,
};

typedef ssize_t (*read_func_t)(int, void *, size_t);

void print_bin(uint8_t n)
{
	uint8_t l = sizeof(n) * 8;
	int i;

	for (i = l - 1; i >= 0; i--)
		printf("%d", (n & (1 << i))  != 0);
}

static int parse_size(const char *arg, size_t *size)
{
	char *end;
	unsigned long long value;

	if (!arg || arg[0] < '0' || arg[0] > '9')
		return -1;

	errno = 0;
	value = strtoull(arg, &end, 10);
	if (errno == ERANGE || *end != '\0' || value == 0 ||
	    value > (unsigned long long)SSIZE_MAX)
		return -1;

	*size = (size_t)value;
	return 0;
}

static int read_full(int fd, void *buffer, size_t size, read_func_t read_func)
{
	size_t bytes_read = 0;

	while (bytes_read < size) {
		ssize_t result = read_func(fd, (uint8_t *)buffer + bytes_read,
					   size - bytes_read);

		if (result > 0) {
			bytes_read += (size_t)result;
			continue;
		}
		if (result == 0)
			return READ_EOF;
		if (errno == EINTR)
			continue;
		return READ_ERROR;
	}

	return READ_COMPLETE;
}

int telem_test(const char *telem_dev, size_t size)
{
	uint8_t *ptr;
	int fd;
	int status;

	fd = open(telem_dev, O_RDONLY);
	if (fd == -1) {
		printf("open telem device failure with %s!\n", telem_dev);
		return -1;
	}
	ptr = malloc(size);
	if (!ptr) {
		printf("malloc failure\n");
		close(fd);
		return -1;
	}
	status = read_full(fd, ptr, size, read);
	if (status != READ_COMPLETE) {
		if (status == READ_EOF)
			printf("unexpected EOF reading telem device %s!\n",
			       telem_dev);
		else
			printf("read telem device %s failure: %s\n",
			       telem_dev, strerror(errno));
		free(ptr);
		close(fd);
		return -1;
	}
	for (size_t i = size; i-- > 0;) {
		printf("telem value 0x%zx= ", i);
		print_bin(ptr[i]);
		printf("\n");
	}
	free(ptr);
	close(fd);
	return 0;
}

int main(int argc, char *argv[])
{
	int result = 2;
	int cmd;
	const char *dev;
	size_t size;

	if (argc != 4) {
		fprintf(stderr,
			"Usage: %s <cmd> <dev> <size>\n",
			argv[0]);
		return 2;
	}

	cmd = atoi(argv[1]);
	dev = argv[2];
	if (parse_size(argv[3], &size) != 0) {
		fprintf(stderr, "Invalid telemetry size: %s\n", argv[3]);
		return 2;
	}
	printf("cmd = %d, dev = %s, size = %zu\n", cmd, dev, size);

	switch (cmd) {
	case 1:
		result = telem_test(dev, size);
		break;
	default:
		printf("Command is not correct!\n");
		break;
	}
	printf("CASE result = %d\n", result);
	return result;
}
