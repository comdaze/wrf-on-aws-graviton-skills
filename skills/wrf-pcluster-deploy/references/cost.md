# 费用估算

创建集群前要给用户报每小时费用上限：头节点一直计费，每个队列最多 `max` 个节点同时计费，FSx 另算。

## 参考单价
按需价格，Linux，共享租户，2026-11 在 cn-northwest-1（宁夏）实测：

| 机型 | 用途 | 单价（¥/小时） |
|--|--|--|
| c8g.2xlarge | 头节点（默认） | 1.566 |
| c8g.16xlarge | `small` 队列 | 12.531 |
| c8g.24xlarge | `large24` 队列，或 `large:c8g.24xlarge:efa` | 18.796 |

- 价格会变，以上只用来估数量级。其他区域（包括 cn-north-1）、其他机型（例如 `large` 预设的 c8g.48xlarge）和最新价格，用下面的 AWS Price List API 查。
- 上限 = 头节点单价 + Σ（队列 `max` × 该队列机型单价）。例如头节点 c8g.2xlarge + `small:max=8` + `large24:max=2`：1.566 + 8 × 12.531 + 2 × 18.796 ≈ ¥139.4/小时。
- 不含：FSx（按容量和吞吐档位，服务代码 `AmazonFSx`）、EBS 根卷、NAT 网关、跨可用区和公网流量、CloudWatch Logs。

## 用 Price List API 查价
Price List Query API 的端点和资源所在区域无关，按分区选：
- 中国区（cn-north-1、cn-northwest-1 的价格都在这里，单位 CNY）：`--region cn-northwest-1`，端点 `api.pricing.cn-northwest-1.amazonaws.com.cn`，用 aws-cn 分区的凭证。
- 全球区域（单位 USD）：`--region us-east-1`（也可以 `ap-south-1`、`eu-central-1`），端点 `api.pricing.us-east-1.amazonaws.com`。

出处：AWS 文档 "Finding services and products using AWS Price List Query API"
（[全球](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/using-price-list-query-api.html)，
[中国区](https://docs.amazonaws.cn/en_us/awsaccountbilling/latest/aboutv2/using-price-list-query-api.html)）和
[AWS Billing and Cost Management endpoints](https://docs.aws.amazon.com/general/latest/gr/billing.html)。
需要 `pricing:GetProducts` 权限（只读）。

```bash
PRICING_REGION=cn-northwest-1     # 全球区域用 us-east-1
REGION=cn-northwest-1             # 要部署的区域
for t in c8g.2xlarge c8g.16xlarge c8g.24xlarge c8g.48xlarge; do
  aws pricing get-products --region "$PRICING_REGION" --service-code AmazonEC2 --output json \
    --filters Type=TERM_MATCH,Field=instanceType,Value="$t" \
              Type=TERM_MATCH,Field=regionCode,Value="$REGION" \
              Type=TERM_MATCH,Field=operatingSystem,Value=Linux \
              Type=TERM_MATCH,Field=tenancy,Value=Shared \
              Type=TERM_MATCH,Field=preInstalledSw,Value=NA \
              Type=TERM_MATCH,Field=capacitystatus,Value=Used |
  python3 -c '
import json, sys
t = sys.argv[1]
for item in json.load(sys.stdin)["PriceList"]:
    for term in json.loads(item)["terms"]["OnDemand"].values():
        for dim in term["priceDimensions"].values():
            for cur, v in dim["pricePerUnit"].items():
                print(t, cur, v, dim["unit"])
' "$t"
done
```
每个机型应只打印一行；多于一行时把过滤条件补全（例如再加 `Field=licenseModel,Value="No License required"`）。
