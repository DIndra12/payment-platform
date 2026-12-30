FROM nginx:alpine
COPY bank.html index.html /usr/share/nginx/html/
# On AWS the load balancer serves Keycloak on the same host, so the token URL is relative.
RUN sed -i 's#http://localhost:8090##' /usr/share/nginx/html/index.html
COPY nginx.ecs.conf /etc/nginx/conf.d/default.conf
