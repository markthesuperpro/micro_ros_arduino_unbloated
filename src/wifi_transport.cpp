#if defined(ESP32) || defined(TARGET_PORTENTA_H7_M7) || defined(ARDUINO_GIGA) || defined(ARDUINO_NANO_RP2040_CONNECT) || defined(ARDUINO_WIO_TERMINAL) || defined(BOARD_WITH_ESP_AT) || defined(ARDUINO_UNOR4_WIFI) || defined(ARDUINO_OPTA)
#include <Arduino.h>

#if defined(ESP32) || defined(TARGET_PORTENTA_H7_M7) || defined(ARDUINO_GIGA) || defined(ARDUINO_OPTA)
#include <WiFi.h>
#if !defined(CONFIG_IDF_TARGET_ESP32C3)
#include <WiFiUdp.h>
#endif
#elif defined(ARDUINO_NANO_RP2040_CONNECT)
#include <SPI.h>
#include <WiFiNINA.h>
#elif defined(ARDUINO_WIO_TERMINAL)
#include <rpcWiFi.h>
#include <WiFiUdp.h>
#elif defined(BOARD_WITH_ESP_AT)
#include <WiFiEspAT.h>
#elif defined(ARDUINO_UNOR4_WIFI)
#include <WiFiS3.h>
#endif

#include <micro_ros_arduino.h>

#if defined(CONFIG_IDF_TARGET_ESP32C3)
#include <errno.h>
#include <fcntl.h>
#include <lwip/inet.h>
#include <lwip/sockets.h>
#include <sys/time.h>
#include <unistd.h>

#ifndef MICRO_ROS_ESP32C3_WIFI_CONNECT_TIMEOUT_MS
#define MICRO_ROS_ESP32C3_WIFI_CONNECT_TIMEOUT_MS 15000U
#endif
#endif

extern "C"
{

#if defined(CONFIG_IDF_TARGET_ESP32C3)

  // Use one connected UDP socket. The OS selects an ephemeral local port,
  // and connect() filters received datagrams to the configured agent.
  static int udp_socket = -1;
  static IPAddress udp_local_ip;
  static IPAddress udp_agent_ip;
  static uint16_t udp_agent_port = 0;

  static void arduino_wifi_transport_socket_close()
  {
    if (udp_socket >= 0)
    {
      close(udp_socket);
      udp_socket = -1;
    }

    udp_local_ip = IPAddress(0, 0, 0, 0);
    udp_agent_ip = IPAddress(0, 0, 0, 0);
    udp_agent_port = 0;
  }

  static bool arduino_wifi_transport_valid_locator(const struct micro_ros_agent_locator * locator)
  {
    if (locator == NULL || locator->port <= 0 || locator->port > 65535)
    {
      return false;
    }

    const uint8_t first_octet = locator->address[0];
    return first_octet != 0 && first_octet != 127 && first_octet < 224;
  }

  static bool arduino_wifi_transport_ensure_socket(const struct micro_ros_agent_locator * locator)
  {
    if (!arduino_wifi_transport_valid_locator(locator))
    {
      arduino_wifi_transport_socket_close();
      return false;
    }

    if (WiFi.status() != WL_CONNECTED)
    {
      arduino_wifi_transport_socket_close();
      return false;
    }

    const IPAddress current_local_ip = WiFi.localIP();
    if (current_local_ip == IPAddress(0, 0, 0, 0))
    {
      arduino_wifi_transport_socket_close();
      return false;
    }

    if (udp_socket >= 0)
    {
      const bool same_endpoint =
          udp_local_ip == current_local_ip &&
          udp_agent_ip == locator->address &&
          udp_agent_port == (uint16_t)locator->port;

      if (same_endpoint)
      {
        return true;
      }

      // The DHCP lease or configured Agent may have changed while Wi-Fi
      // reconnected. Never keep sending through a socket bound to old state.
      arduino_wifi_transport_socket_close();
    }

    const int socket_fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (socket_fd < 0)
    {
      return false;
    }

    // Keep writes non-blocking so a full lwIP/Wi-Fi TX queue cannot stall the
    // micro-ROS executor. Reads are still waited for with select() below.
    const int socket_flags = fcntl(socket_fd, F_GETFL, 0);
    if (socket_flags < 0 || fcntl(socket_fd, F_SETFL, socket_flags | O_NONBLOCK) < 0)
    {
      close(socket_fd);
      return false;
    }

    struct sockaddr_in agent = {};
    agent.sin_family = AF_INET;
    agent.sin_port = htons((uint16_t)locator->port);
    agent.sin_addr.s_addr = (uint32_t)locator->address;

    if (connect(socket_fd, (struct sockaddr *)&agent, sizeof(agent)) < 0)
    {
      close(socket_fd);
      return false;
    }

    udp_socket = socket_fd;
    udp_local_ip = current_local_ip;
    udp_agent_ip = locator->address;
    udp_agent_port = (uint16_t)locator->port;
    return true;
  }

  bool arduino_wifi_transport_open(struct uxrCustomTransport * transport)
  {
    if (transport == NULL)
    {
      return false;
    }

    const struct micro_ros_agent_locator * locator =
        (const struct micro_ros_agent_locator *)transport->args;

    if (!arduino_wifi_transport_valid_locator(locator))
    {
      return false;
    }

    // WL_CONNECTED confirms association; DHCP may still be assigning an IP.
    // Wait for both conditions without restarting an association already in progress.
    const uint32_t start_time = millis();
    while ((WiFi.status() != WL_CONNECTED ||
            WiFi.localIP() == IPAddress(0, 0, 0, 0)) &&
           (uint32_t)(millis() - start_time) < MICRO_ROS_ESP32C3_WIFI_CONNECT_TIMEOUT_MS)
    {
      delay(10);
    }

    if (WiFi.status() != WL_CONNECTED ||
        WiFi.localIP() == IPAddress(0, 0, 0, 0))
    {
      return false;
    }

    return arduino_wifi_transport_ensure_socket(locator);
  }

  bool arduino_wifi_transport_close(struct uxrCustomTransport * transport)
  {
    (void)transport;
    arduino_wifi_transport_socket_close();
    return true;
  }

  size_t arduino_wifi_transport_write(
      struct uxrCustomTransport * transport,
      const uint8_t * buf,
      size_t len,
      uint8_t * errcode)
  {
    if (errcode != NULL)
    {
      *errcode = 0;
    }

    if (transport == NULL || transport->args == NULL || buf == NULL || len == 0)
    {
      if (errcode != NULL)
      {
        *errcode = (uint8_t)EINVAL;
      }
      return 0;
    }

    const struct micro_ros_agent_locator * locator =
        (const struct micro_ros_agent_locator *)transport->args;

    if (!arduino_wifi_transport_ensure_socket(locator))
    {
      if (errcode != NULL)
      {
        *errcode = (WiFi.status() == WL_CONNECTED) ? (uint8_t)EHOSTUNREACH : (uint8_t)ENETDOWN;
      }
      return 0;
    }

    // UDP datagrams are atomic: a short write is a failed datagram, not a
    // partially successful XRCE packet. Retry bounded lwIP queue pressure
    // without allocating or copying a second application-side packet buffer.
    uint8_t backpressure_retries = 0;
    uint8_t interrupt_retries = 0;
    uint8_t backoff_ms = 1;

    for (;;)
    {
      const ssize_t sent = send(udp_socket, buf, len, 0);
      if (sent == (ssize_t)len)
      {
        return len;
      }

      if (sent >= 0)
      {
        if (errcode != NULL)
        {
          *errcode = (uint8_t)EIO;
        }
        return 0;
      }

      const int error = errno;
      const bool backpressure_error =
          error == EAGAIN || error == EWOULDBLOCK ||
          error == ENOMEM || error == ENOBUFS;

      // An interrupted syscall is not queue pressure; retry it immediately,
      // but cap repeated interruptions to prevent a spin loop.
      if (error == EINTR && interrupt_retries < 3)
      {
        ++interrupt_retries;
        continue;
      }

      // Retry transient Wi-Fi/lwIP TX-buffer exhaustion with 1, 2, then 4 ms
      // backoff (7 ms maximum). Do not add a heap queue or block indefinitely.
      if (backpressure_error && backpressure_retries < 3)
      {
        delay(backoff_ms);
        backoff_ms <<= 1;
        ++backpressure_retries;
        continue;
      }

      if (errcode != NULL)
      {
        *errcode = (uint8_t)error;
      }

      // EMSGSIZE describes this datagram, not a broken socket. Keep the
      // socket for transient pressure and size failures; close on hard errors.
      if (!backpressure_error && error != EINTR && error != EMSGSIZE)
      {
        arduino_wifi_transport_socket_close();
      }
      return 0;
    }

    return 0;
  }

  size_t arduino_wifi_transport_read(
      struct uxrCustomTransport * transport,
      uint8_t * buf,
      size_t len,
      int timeout,
      uint8_t * errcode)
  {
    if (errcode != NULL)
    {
      *errcode = 0;
    }

    if (transport == NULL || transport->args == NULL || buf == NULL || len == 0)
    {
      if (errcode != NULL)
      {
        *errcode = (uint8_t)EINVAL;
      }
      return 0;
    }

    const struct micro_ros_agent_locator * locator =
        (const struct micro_ros_agent_locator *)transport->args;

    if (!arduino_wifi_transport_ensure_socket(locator))
    {
      if (errcode != NULL)
      {
        *errcode = (WiFi.status() == WL_CONNECTED) ? (uint8_t)EHOSTUNREACH : (uint8_t)ENETDOWN;
      }
      return 0;
    }

    const uint32_t start_time = millis();
    bool first_check = true;

    for (;;)
    {
      if (WiFi.status() != WL_CONNECTED)
      {
        arduino_wifi_transport_socket_close();
        if (errcode != NULL)
        {
          *errcode = (uint8_t)ENETDOWN;
        }
        return 0;
      }

      uint32_t wait_ms = 100U;
      if (timeout >= 0)
      {
        const uint32_t elapsed = (uint32_t)(millis() - start_time);
        if (elapsed >= (uint32_t)timeout && !first_check)
        {
          return 0;
        }

        const uint32_t remaining = elapsed < (uint32_t)timeout
            ? (uint32_t)timeout - elapsed
            : 0U;
        if (remaining < wait_ms)
        {
          wait_ms = remaining;
        }
      }

      fd_set read_set;
      FD_ZERO(&read_set);
      FD_SET(udp_socket, &read_set);

      struct timeval wait_time;
      wait_time.tv_sec = wait_ms / 1000U;
      wait_time.tv_usec = (wait_ms % 1000U) * 1000U;

      const int ready = select(udp_socket + 1, &read_set, NULL, NULL, &wait_time);
      first_check = false;

      if (ready > 0)
      {
        // recvmsg() exposes the original datagram length and sets MSG_TRUNC
        // when the XRCE packet does not fit in the caller-provided buffer.
        // Never pass a truncated packet to the Micro XRCE-DDS decoder.
        struct iovec receive_vector = {};
        receive_vector.iov_base = buf;
        receive_vector.iov_len = len;

        struct msghdr receive_message = {};
        receive_message.msg_iov = &receive_vector;
        receive_message.msg_iovlen = 1;

        const ssize_t received = recvmsg(udp_socket, &receive_message, 0);
        if (received >= 0)
        {
          if ((size_t)received > len || (receive_message.msg_flags & MSG_TRUNC) != 0)
          {
            if (errcode != NULL)
            {
              *errcode = (uint8_t)EMSGSIZE;
            }
            return 0;
          }

          return (size_t)received;
        }

        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR)
        {
          continue;
        }

        if (errcode != NULL)
        {
          *errcode = (uint8_t)error;
        }
        arduino_wifi_transport_socket_close();
        return 0;
      }

      if (ready < 0)
      {
        const int error = errno;
        if (error == EINTR)
        {
          continue;
        }

        if (errcode != NULL)
        {
          *errcode = (uint8_t)error;
        }
        arduino_wifi_transport_socket_close();
        return 0;
      }

      if (timeout >= 0 && (uint32_t)(millis() - start_time) >= (uint32_t)timeout)
      {
        return 0;
      }
    }
  }

#else

  static WiFiUDP udp_client;

  bool arduino_wifi_transport_open(struct uxrCustomTransport * transport)
  {
    struct micro_ros_agent_locator * locator = (struct micro_ros_agent_locator *) transport->args;
    udp_client.begin(locator->port);
    return true;
  }

  bool arduino_wifi_transport_close(struct uxrCustomTransport * transport)
  {
    udp_client.stop();
    return true;
  }

  size_t arduino_wifi_transport_write(struct uxrCustomTransport * transport, const uint8_t *buf, size_t len, uint8_t *errcode)
  {
    (void)errcode;
    struct micro_ros_agent_locator * locator = (struct micro_ros_agent_locator *) transport->args;

    udp_client.beginPacket(locator->address, locator->port);
    size_t sent = udp_client.write(buf, len);
    udp_client.endPacket();
    udp_client.flush();

    return sent;
  }

  size_t arduino_wifi_transport_read(struct uxrCustomTransport * transport, uint8_t *buf, size_t len, int timeout, uint8_t *errcode)
  {
    (void) errcode;

    uint32_t start_time = millis();

    while(millis() - start_time < timeout && udp_client.parsePacket() == 0){
      delay(1);
    }

    int readed  = udp_client.read(buf, len);

    return (readed < 0) ? 0 : readed;
  }

#endif
}

#endif
