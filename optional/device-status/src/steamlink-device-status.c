#define _POSIX_C_SOURCE 200112L
#include <dirent.h>
#include <errno.h>
#include <linux/netlink.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#include <signal.h>
#include <sys/select.h>
#ifndef HEARTBEAT_SECONDS
#define HEARTBEAT_SECONDS 20
#endif
#ifndef CONFIG_PATH
#define CONFIG_PATH "/mnt/config/usb-proxy/usb-proxy.conf"
#endif
#ifndef HOST_PATH
#define HOST_PATH "/mnt/config/steamlink-usbip.conf"
#endif

struct cfg { char host[128], port[16], user[128], pass[128], id[128]; };
static struct cfg c;
static int mqtt_fd = -1;
static volatile sig_atomic_t stopping;
#ifndef KEEPALIVE_SECONDS
#define KEEPALIVE_SECONDS 30
#endif
#ifndef IO_SECONDS
#define IO_SECONDS 5
#endif
static time_t last_rx, last_tx, last_ping;
static int ping_pending, ping_bytes;
static time_t monotime(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec;}
static int ready(int fd,int writing,time_t deadline){while(!stopping){fd_set fds;struct timeval tv;time_t left=deadline-monotime();int n;if(left<=0)return -1;tv.tv_sec=left;tv.tv_usec=0;FD_ZERO(&fds);FD_SET(fd,&fds);n=select(fd+1,writing?NULL:&fds,writing?&fds:NULL,NULL,&tv);if(n>0)return 0;if(n<0&&errno==EINTR)continue;return -1;}return -1;}
static void stop_reporter(int sig) { (void)sig; stopping = 1; }
static void drop_mqtt(void) { if (mqtt_fd >= 0) close(mqtt_fd); mqtt_fd = -1; }
static int enc(unsigned char *p,const char *s){size_t n=strlen(s);if(n>65535)return -1;p[0]=(unsigned char)(n>>8);p[1]=(unsigned char)n;memcpy(p+2,s,n);return (int)n+2;}
static int rem_len(unsigned char *p,int n){int i=0;do{int d=n%128;n/=128;if(n)d|=128;p[i++]=(unsigned char)d;}while(n);return i;}
static int send_all(int fd,const unsigned char *p,size_t n){time_t deadline=monotime()+IO_SECONDS;while(n){ssize_t w;if(ready(fd,1,deadline))return -1;w=send(fd,p,n,MSG_DONTWAIT);if(w<0&&(errno==EINTR||errno==EAGAIN||errno==EWOULDBLOCK))continue;if(w<=0)return -1;p+=w;n-=(size_t)w;}return 0;}
static int json_escape(char *out,size_t cap,const char *in){size_t used=0;while(*in){unsigned char ch=(unsigned char)*in++;char esc[7];const char *s=NULL;if(ch=='"'||ch=='\\'){esc[0]='\\';esc[1]=(char)ch;esc[2]=0;s=esc;}else if(ch=='\n')s="\\n";else if(ch=='\r')s="\\r";else if(ch=='\t')s="\\t";else if(ch<32){snprintf(esc,sizeof esc,"\\u%04x",ch);s=esc;}if(s){size_t n=strlen(s);if(used+n+1>cap)return -1;memcpy(out+used,s,n);used+=n;}else{if(used+2>cap)return -1;out[used++]=(char)ch;}}out[used]=0;return 0;}
static void read_cfg(const char *path){FILE*f=fopen(path,"r");char line[512];if(!f)return;while(fgets(line,sizeof line,f)){char*eq;line[strcspn(line,"\r\n")]=0;eq=strchr(line,'=');if(!eq)continue;*eq++=0;if(!strcmp(line,"MQTT_HOST"))snprintf(c.host,sizeof c.host,"%s",eq);else if(!strcmp(line,"MQTT_PORT"))snprintf(c.port,sizeof c.port,"%s",eq);else if(!strcmp(line,"MQTT_USER"))snprintf(c.user,sizeof c.user,"%s",eq);else if(!strcmp(line,"MQTT_PASSWORD"))snprintf(c.pass,sizeof c.pass,"%s",eq);}fclose(f);}
static void read_host(void){FILE*f=fopen(HOST_PATH,"r");char line[256];if(!f)return;while(fgets(line,sizeof line,f))if(!strncmp(line,"STEAMLINK_HOSTNAME=",19)){char*v=line+19;v[strcspn(v,"\r\n")]=0;snprintf(c.id,sizeof c.id,"%.*s",(int)sizeof c.id-1,v);}fclose(f);}
/* One live MQTT session owns the retained Last Will. */
static int connect_mqtt(void) {
    struct sockaddr_in address;
    struct timeval timeout = {5, 0};
    unsigned char packet[8192], *p;
    char *end, will_topic[256];
    unsigned long port_num;
    int fd, flags = 0x26, rem, rl, got = 0, one = 1, idle = 30, interval = 5, probes = 3, error;
    socklen_t error_len = sizeof error;
    time_t deadline;
    if (mqtt_fd >= 0) return 0;
    if (!c.host[0] || !c.id[0] || (c.pass[0] && !c.user[0])) return -1;
    port_num = strtoul(c.port, &end, 10);
    if (!*c.port || *end || port_num < 1 || port_num > 65535) return -1;
    memset(&address, 0, sizeof address);
    address.sin_family = AF_INET;
    address.sin_port = htons((unsigned short)port_num);
    if (inet_pton(AF_INET, c.host, &address.sin_addr) != 1) return -1;
    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof idle);
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &interval, sizeof interval);
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &probes, sizeof probes);
    if (fcntl(fd, F_SETFL, O_NONBLOCK) < 0) { close(fd); return -1; }
    if (connect(fd, (struct sockaddr *)&address, sizeof address) &&
        (errno != EINPROGRESS || ready(fd, 1, monotime()+IO_SECONDS) ||
         getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &error_len) || error)) { close(fd); return -1; }
    snprintf(will_topic, sizeof will_topic, "steamlink/%s/availability", c.id);
    packet[0] = 0x10; p = packet + 5;
    p += enc(p, "MQTT"); *p++ = 4;
    if (c.user[0]) flags |= 0x80;
    if (c.pass[0]) flags |= 0x40;
    *p++ = (unsigned char)flags;
    *p++ = 0; *p++ = KEEPALIVE_SECONDS;
    p += enc(p, c.id); p += enc(p, will_topic); p += enc(p, "offline");
    if (c.user[0]) { p += enc(p, c.user); if (c.pass[0]) p += enc(p, c.pass); }
    rem = (int)(p - (packet + 5)); rl = rem_len(packet + 1, rem);
    memmove(packet + 1 + rl, packet + 5, (size_t)rem);
    if (send_all(fd, packet, (size_t)(1 + rl + rem)) < 0) { close(fd); return -1; }
    deadline = monotime()+IO_SECONDS;
    while (got < 4) {
        int n;
        if (ready(fd, 0, deadline)) break;
        n = (int)recv(fd, packet + got, (size_t)(4 - got), 0);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (n <= 0) break;
        got += n;
    }
    if (got != 4 || packet[0] != 0x20 || packet[1] != 2 || packet[3]) { close(fd); return -1; }
    mqtt_fd = fd; last_rx = last_tx = last_ping = monotime(); ping_pending = ping_bytes = 0;
    fprintf(stderr, "mqtt connected at %ld\n", (long)time(NULL));
    return 0;
}
static int publish(const char *topic, const char *body) {
    unsigned char packet[8192], payload[8192], *p = payload;
    int n, rem, rl;
    if (mqtt_fd < 0) return -1;
    n = enc(p, topic); if (n < 0) return -1; p += n;
    n = (int)strlen(body);
    if (n > (int)(sizeof payload - (size_t)(p - payload))) return -1;
    memcpy(p, body, (size_t)n); p += n;
    rem = (int)(p - payload);
    /* Retain discovery and availability; never replay stale state as fresh. */
    packet[0] = strstr(topic, "/status") ? 0x30 : 0x31;
    rl = rem_len(packet + 1, rem); memcpy(packet + 1 + rl, payload, (size_t)rem);
    if (send_all(mqtt_fd, packet, (size_t)(1 + rl + rem)) < 0) { drop_mqtt(); return -1; }
    last_tx = monotime();
    return 0;
}
static int count(const char *path,const char *prefix,char *out,size_t cap){DIR*dir=opendir(path);struct dirent*entry;int n=0;size_t used=0,plen=strlen(prefix);if(!dir)return 0;while((entry=readdir(dir)))if(strcmp(entry->d_name,".")&&strcmp(entry->d_name,"..")&&!strncmp(entry->d_name,prefix,plen)){n++;if(out&&used+strlen(entry->d_name)+2<cap)used+=(size_t)snprintf(out+used,cap-used,"%s%s",used?",":"",entry->d_name);}closedir(dir);return n;}
static int shared_count(void){DIR*dir=opendir("/sys/bus/usb/drivers/usbip-host");struct dirent*entry;int n=0;if(!dir)return 0;while((entry=readdir(dir)))if(strcmp(entry->d_name,".")&&strcmp(entry->d_name,"..")&&strcmp(entry->d_name,"bind")&&strcmp(entry->d_name,"unbind")&&strcmp(entry->d_name,"uevent")&&strcmp(entry->d_name,"module"))n++;closedir(dir);return n;}
static void push(const char *event){char maps[1024]="",id[256],maps_json[2048],event_json[512],topic[256],availability[256],body[4096],discovery[4096];int inputs=count("/dev/input","event",maps,sizeof maps),usb=count("/sys/bus/usb/devices","",NULL,0),shared=shared_count();if(connect_mqtt())return;if(json_escape(id,sizeof id,c.id)||json_escape(maps_json,sizeof maps_json,maps)||json_escape(event_json,sizeof event_json,event))return;snprintf(topic,sizeof topic,"steamlink/%s/status",c.id);snprintf(availability,sizeof availability,"steamlink/%s/availability",c.id);snprintf(body,sizeof body,"{\"state\":\"online\",\"device_id\":\"%s\",\"ts\":%ld,\"mapping_count\":%d,\"dev_mappings\":\"%s\",\"usb_count\":%d,\"shared_count\":%d,\"shared\":%s,\"last_uevent\":\"%s\"}",id,(long)time(NULL),inputs,maps_json,usb,shared,shared?"true":"false",event_json);if(publish(availability,"online")||publish(topic,body))return;snprintf(topic,sizeof topic,"homeassistant/sensor/%s/device_status/config",c.id);snprintf(discovery,sizeof discovery,"{\"name\":\"Native status\",\"expire_after\":60,\"entity_category\":\"diagnostic\",\"unique_id\":\"%s_device_status\",\"state_topic\":\"steamlink/%s/status\",\"availability_topic\":\"%s\",\"payload_available\":\"online\",\"payload_not_available\":\"offline\",\"value_template\":\"{{ value_json.state }}\",\"json_attributes_topic\":\"steamlink/%s/status\",\"device\":{\"identifiers\":[\"%s\"],\"name\":\"%s\",\"manufacturer\":\"Valve\",\"model\":\"Steam Link\"}}",id,id,availability,id,id,id);if(publish(topic,discovery))return;
    snprintf(topic,sizeof topic,"homeassistant/binary_sensor/%s/connectivity/config",c.id);
    snprintf(discovery,sizeof discovery,"{\"name\":\"Connectivity\",\"unique_id\":\"%s_connectivity\",\"device_class\":\"connectivity\",\"entity_category\":\"diagnostic\",\"state_topic\":\"steamlink/%s/availability\",\"payload_on\":\"online\",\"payload_off\":\"offline\",\"expire_after\":60,\"device\":{\"identifiers\":[\"%s\"],\"name\":\"%s\",\"manufacturer\":\"Valve\",\"model\":\"Steam Link\"}}",id,id,id,id);
    publish(topic,discovery);
}
int main(void) {
    int fd, n, i;
    char buffer[8192], event[256] = "initial";
    struct sockaddr_nl address;
    struct timespec last, now;
    memset(&c, 0, sizeof c); snprintf(c.port, sizeof c.port, "1883");
    read_cfg(CONFIG_PATH); read_host();
    signal(SIGTERM, stop_reporter); signal(SIGINT, stop_reporter); signal(SIGPIPE, SIG_IGN);
    fd = socket(AF_NETLINK, SOCK_DGRAM, NETLINK_KOBJECT_UEVENT);
    if (fd < 0) return 1;
    memset(&address, 0, sizeof address);
    address.nl_family = AF_NETLINK; address.nl_pid = getpid(); address.nl_groups = 1;
    if (bind(fd, (struct sockaddr *)&address, sizeof address) < 0) { close(fd); return 1; }
    push(event); clock_gettime(CLOCK_MONOTONIC, &last);
    while (!stopping) {
        fd_set readfds; struct timeval wait = {1, 0};
        int maxfd = fd;
        FD_ZERO(&readfds); FD_SET(fd, &readfds);
        if (mqtt_fd >= 0) { FD_SET(mqtt_fd, &readfds); if (mqtt_fd > maxfd) maxfd = mqtt_fd; }
        n = select(maxfd + 1, &readfds, NULL, NULL, &wait);
        if (n < 0) { if (errno == EINTR) continue; break; }
        if (mqtt_fd >= 0 && FD_ISSET(mqtt_fd, &readfds)) {
            n = (int)recv(mqtt_fd, buffer, sizeof buffer, 0);
            if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) drop_mqtt();
            /* No subscriptions: the only valid post-CONNACK input is PINGRESP. */
            for (i = 0; i < n && mqtt_fd >= 0; i++) {
                if ((unsigned char)buffer[i] != (ping_bytes ? 0 : 0xd0)) { drop_mqtt(); break; }
                if (++ping_bytes == 2) { ping_bytes = 0; ping_pending = 0; last_rx = monotime(); }
            }
        }
        if (FD_ISSET(fd, &readfds)) {
            n = (int)recv(fd, buffer, sizeof buffer - 1, MSG_DONTWAIT);
            if (n > 0) {
                buffer[n] = 0;
                if (strstr(buffer, "/input") || strstr(buffer, "DEVTYPE=usb") || strstr(buffer, "usbip")) {
                    for (i = 0; i < n && i < (int)sizeof event - 1; i++) event[i] = buffer[i] ? buffer[i] : ' ';
                    event[i] = 0; push(event);
                }
            }
        }
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (mqtt_fd >= 0 && now.tv_sec-last_rx >= KEEPALIVE_SECONDS*3/2) {
            fprintf(stderr, "mqtt inbound timeout at %ld\n", (long)time(NULL)); drop_mqtt();
        }
        /* QoS 0 publishes get no reply: probe even on an active connection. */
        if (mqtt_fd >= 0 && !ping_pending && (now.tv_sec-last_tx >= KEEPALIVE_SECONDS || now.tv_sec-last_ping >= KEEPALIVE_SECONDS)) {
            unsigned char ping[] = {0xc0, 0};
            if (send_all(mqtt_fd, ping, sizeof ping)) drop_mqtt();
            else { ping_pending = 1; last_tx = last_ping = monotime(); }
        }
        if (now.tv_sec - last.tv_sec >= HEARTBEAT_SECONDS) { push(event); last = now; }
    }
    if (mqtt_fd >= 0) {
        char topic[256]; unsigned char disconnect[] = {0xe0, 0};
        snprintf(topic, sizeof topic, "steamlink/%s/availability", c.id);
        publish(topic, "offline"); send_all(mqtt_fd, disconnect, sizeof disconnect);
    }
    drop_mqtt(); close(fd); return 0;
}
