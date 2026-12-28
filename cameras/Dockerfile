FROM golang:1.27-alpine AS build
ENV CGO_ENABLED=0
RUN go install -trimpath -ldflags="-s -w" github.com/AlexxIT/go2rtc@v1.11.0
WORKDIR /src
COPY . .
RUN go build -trimpath -ldflags="-s -w" -o /go/bin/cameras .

FROM alpine:3.23
RUN apk add --no-cache ffmpeg
COPY --from=build /go/bin/go2rtc /go/bin/cameras /usr/local/bin/
CMD ["cameras"]
