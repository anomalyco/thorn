FROM scratch
COPY thorn busybox job /
COPY registry /registry
COPY --chmod=1777 tmp /tmp
ENTRYPOINT ["/busybox", "sh", "/job"]
