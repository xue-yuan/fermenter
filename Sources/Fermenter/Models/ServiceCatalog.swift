import Foundation

enum ServiceCatalog {
    private static let defaultPorts: [String: UInt16] = [
        "redis": 6379,
        "valkey": 6379,
        "keydb": 6379,
        "postgresql": 5432,
        "mysql": 3306,
        "mariadb": 3306,
        "percona-server": 3306,
        "mongodb-community": 27017,
        "nginx": 8080,
        "httpd": 8080,
        "caddy": 2019,
        "rabbitmq": 5672,
        "memcached": 11211,
        "elasticsearch": 9200,
        "elasticsearch-full": 9200,
        "opensearch": 9200,
        "kibana": 5601,
        "influxdb": 8086,
        "grafana": 3000,
        "prometheus": 9090,
        "minio": 9000,
        "mailpit": 8025,
        "mailhog": 8025,
        "consul": 8500,
        "vault": 8200,
        "etcd": 2379,
        "nats-server": 4222,
        "kafka": 9092,
        "zookeeper": 2181,
        "cassandra": 9042,
        "couchdb": 5984,
        "neo4j": 7474,
        "clickhouse": 8123,
        "jenkins": 8080,
        "jenkins-lts": 8080,
        "tomcat": 8080,
        "php": 9000,
        "ollama": 11434,
        "dnsmasq": 53,
        "unbound": 53,
    ]

    static func defaultPort(for service: BrewService) -> UInt16? {
        defaultPorts[service.baseName] ?? defaultPorts[service.name]
    }

    static func connectionURL(for service: BrewService, port: UInt16) -> String? {
        switch service.baseName {
        case "postgresql": return "postgresql://localhost:\(port)/"
        case "redis", "valkey", "keydb": return "redis://localhost:\(port)"
        case "mysql", "mariadb", "percona-server": return "mysql://root@localhost:\(port)"
        case "mongodb-community": return "mongodb://localhost:\(port)"
        case "rabbitmq": return "amqp://guest:guest@localhost:\(port)"
        case "memcached": return "localhost:\(port)"
        case "nats-server": return "nats://localhost:\(port)"
        default: return nil
        }
    }

    static func configValidator(for service: BrewService, prefix: String) -> [String]? {
        let candidates: [String: [String]] = [
            "nginx": ["\(prefix)/bin/nginx", "-t"],
            "httpd": ["\(prefix)/bin/apachectl", "-t"],
            "caddy": ["\(prefix)/bin/caddy", "validate", "--config", "\(prefix)/etc/Caddyfile"],
            "dnsmasq": ["\(prefix)/sbin/dnsmasq", "--test"],
        ]
        guard let command = candidates[service.baseName],
            FileManager.default.isExecutableFile(atPath: command[0])
        else { return nil }
        return command
    }

    static func conventionalConfigPaths(for service: BrewService, etc: String) -> [String] {
        let name = service.name
        let base = service.baseName
        var paths = [
            "\(etc)/\(name).conf",
            "\(etc)/\(base).conf",
            "\(etc)/\(name)/\(name).conf",
            "\(etc)/\(base)/\(base).conf",
            "\(etc)/\(name).yml",
            "\(etc)/\(base).yml",
            "\(etc)/\(base)/\(base).yml",
            "\(etc)/\(base).yaml",
            "\(etc)/\(base).toml",
        ]
        switch base {
        case "nginx":
            paths.insert(contentsOf: ["\(etc)/\(name)/nginx.conf", "\(etc)/nginx/nginx.conf"], at: 0)
        case "httpd":
            paths.insert("\(etc)/httpd/httpd.conf", at: 0)
        case "mysql", "mariadb", "percona-server":
            paths.insert("\(etc)/my.cnf", at: 0)
        case "mongodb-community":
            paths.insert("\(etc)/mongod.conf", at: 0)
        case "caddy":
            paths.insert("\(etc)/Caddyfile", at: 0)
        case "php":
            let versions: [String]
            if name.contains("@") {
                versions = [String(name.split(separator: "@").last ?? "")]
            } else {
                versions =
                    ((try? FileManager.default.contentsOfDirectory(atPath: "\(etc)/php")) ?? [])
                    .sorted().reversed()
            }
            paths.insert(contentsOf: versions.map { "\(etc)/php/\($0)/php-fpm.conf" }, at: 0)
        default:
            break
        }
        return paths
    }
}
