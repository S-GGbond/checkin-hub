import unittest

from web_checkin.qoder_tool import QoderTool

CREDIT = {"actionType": "CLAIM_BENEFIT", "benefit": {"kind": "CREDITS", "amount": 100}}
PROMO = {"actionType": "VIEW_DETAILS", "benefit": None}


def fake_tool(rewards: dict) -> QoderTool:
    """绕开 __init__，并用内存桩替换发放记录查询，避免单测打真实网络。"""
    tool = object.__new__(QoderTool)
    tool._claimed_today = lambda auth, campaign: rewards.get(campaign.get("campaignId"), False)
    return tool


class QoderStatusTests(unittest.TestCase):
    def test_no_campaign_is_not_checked(self):
        status = fake_tool({})._activity_status([], {})
        self.assertEqual(status, {
            "campaignCount": 0,
            "claimableCount": 0,
            "claimedCount": 0,
            "creditCampaignCount": 0,
            "creditClaimableCount": 0,
            "checked": False,
        })

    def test_claimable_credit_is_not_checked(self):
        status = fake_tool({})._activity_status(
            [{**CREDIT, "campaignId": "a", "claimStatus": "CLAIMABLE"}], {})
        self.assertFalse(status["checked"])
        self.assertEqual(status["creditClaimableCount"], 1)

    def test_claimed_credit_today_is_checked(self):
        status = fake_tool({"a": True})._activity_status(
            [{**CREDIT, "campaignId": "a", "claimStatus": "CLAIMED"}], {})
        self.assertTrue(status["checked"])

    def test_claimed_credit_before_today_is_not_checked(self):
        status = fake_tool({"a": False})._activity_status(
            [{**CREDIT, "campaignId": "a", "claimStatus": "CLAIMED"}], {})
        self.assertFalse(status["checked"])

    def test_claimed_view_details_promo_is_not_checked(self):
        # 订阅促销（VIEW_DETAILS）claim 掉也不发 Credits，不能算今日已签到
        status = fake_tool({"b": True})._activity_status(
            [{**PROMO, "campaignId": "b", "claimStatus": "CLAIMED"}], {})
        self.assertFalse(status["checked"])
        self.assertEqual(status["creditCampaignCount"], 0)
        self.assertEqual(status["claimedCount"], 1)


if __name__ == "__main__":
    unittest.main()
