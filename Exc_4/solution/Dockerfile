# Stage 1 (builder): compile the application
FROM golang:1.27 AS builder
WORKDIR /app
COPY . /app
# remove Windows line endings from the script, then run it; it creates /app/ordersystem
RUN sed -i 's/\r$//' scripts/build-application.sh && sh scripts/build-application.sh

# Stage 2 (run): a small image with only the compiled binary
FROM alpine
WORKDIR /app
COPY --from=builder /app/ordersystem /app/ordersystem
EXPOSE 3000
CMD ["/app/ordersystem"]