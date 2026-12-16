FROM scratch
COPY thorn busybox /
COPY --chmod=1777 tmp /tmp
ENTRYPOINT ["/busybox", "sleep", "900"]
